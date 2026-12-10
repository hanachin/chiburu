# frozen_string_literal: true
require 'digest'
require 'json'
require 'set'
require_relative 'callable_body_closure'
require_relative 'opcode_register_effects'
require_relative 'generic_reachability'
require_relative 'fixed_core_call_frames'
module ChiburuPrototype
  # Compiler-only, normal-edge physical-kind inference. It creates no methods,
  # changes no public lookup, and never fixes an interface conversion call.
  module CoreIntrinsicLinker
    VERSION='core-intrinsic-linker-v1'.freeze
    SENDS=%w[SEND SEND0 SSEND SSEND0].freeze
    TYPES=%w[Array String Hash Integer].freeze
    NORMAL_BOUNDARIES=(GenericReachability::IMPLICIT.keys+%w[GETIV SETIV GETGV SETGV GETSV SETSV GETCV SETCV GETCONST GETMCNST SETCONST SETMCNST GETUPVAR SETUPVAR BLKPUSH HASHADD HASHCAT ARYPUSH ARYCAT ARYSPLAT RESCUE]).freeze
    ZERO={
      'Array'=>{'length'=>'__core_array_length','size'=>'__core_array_length'},
      'String'=>{'length'=>'__core_string_length','size'=>'__core_string_length','bytesize'=>'__core_string_bytesize','empty?'=>'__core_string_empty'},
      'Hash'=>{'length'=>'__core_hash_size','size'=>'__core_hash_size','keys'=>'__core_hash_keys'}
    }.freeze
    RETURNS={
      '__core_array_length'=>'Integer','__core_array_push'=>'Array','__core_array_replace'=>'Array',
      '__core_hash_size'=>'Integer','__core_hash_keys'=>'Array',
      '__core_string_length'=>'Integer','__core_string_bytesize'=>'Integer',
      '__core_string_add'=>'String','__core_string_replace'=>'String',
      
      '__core_string_binary_copy'=>'String','__core_string_force_encoding'=>'String',
      '__core_string_chr'=>'String','__core_string_utf8_chr'=>'String','__core_symbol_text'=>'String'
    }.freeze
    module_function
    def source_digest
      paths=[__FILE__,*FixedCoreCallFrames.source_paths,*%w[callable_body_closure.rb opcode_register_effects.rb generic_reachability.rb core_operations.rb guest_core_operations.rb closure_values.rb app_keyword_entry.rb].map{|p|File.join(__dir__,p)}]
      Digest::SHA256.hexdigest(paths.map{|p|[p,File.binread(p)]}.to_json)
    end
    def unsafe_registers(record,records)
      writes=Set.new;todo=record.fetch('children',[]).map{|id|[id,1]};seen=Set.new
      until todo.empty?
        id,depth=todo.pop;raise Unsupported,'cyclic captured environment tree' unless seen.add?(id)
        child=records.fetch(id)
        child.fetch('instructions').each do |ins|
          a,b,c=ins['args']
          writes << b if ins['op']=='SETUPVAR' && c==depth-1
        end
        todo.concat(child.fetch('children',[]).map{|id|[id,depth+1]})
      end
      writes
    end
    def rule(record,ins,state,self_type)
      return unless SENDS.include?(ins['op']) && !ins['core_operation'] && !ins['core_fixed']
      a,index,count=ins['args'];argc=ins['op'].end_with?('0') ? 0 : count
      return unless argc.is_a?(Integer) && argc.between?(0,14)
      selector=record.fetch('symbols')[index]
      kind=ins['op'].start_with?('SSEND') ? self_type : state[a]
      return unless kind
      operation=ZERO.fetch(kind,{}).fetch(selector,nil) if argc==0
      if kind=='Array'
        operation='__core_array_push' if %w[<< push append].include?(selector) && argc==1
        operation='__core_array_replace' if selector=='replace' && argc==1 && state[a+1]=='Array'
        operation='__core_array_get' if selector=='[]' && argc==1 && state[a+1]=='Integer'
        operation='__core_array_set' if selector=='[]=' && argc==2 && state[a+1]=='Integer'
      elsif kind=='Hash'
        operation='__core_hash_get' if selector=='[]' && argc==1
        operation='__core_hash_set' if selector=='[]=' && argc==2
        operation='__core_hash_has_key' if %w[key? has_key? include? member?].include?(selector) && argc==1
      elsif kind=='String'
        operation='__core_string_byte' if selector=='getbyte' && argc==1 && state[a+1]=='Integer'
        operation='__core_string_setbyte' if selector=='setbyte' && argc==2 && state[a+1]=='Integer' && state[a+2]=='Integer'
        operation='__core_string_replace' if selector=='replace' && argc==1 && state[a+1]=='String'
        operation='__core_string_add' if selector=='+' && argc==1 && state[a+1]=='String'
      end
      operation && {'operation'=>operation,'receiver_kind'=>kind,'public_selector'=>selector}
    end
    def analyze(record,records:,self_type:nil,cfg:nil,upvar_types:{},states_out:nil,fixed_scope:nil)
      return [] unless record.fetch('catch_handlers')==[]
      cfg ||= CallableBodyClosure.new('ireps'=>records.values)
      structural=cfg.analyze_record(record)
      return [] unless structural.complete?
      rows=record.fetch('instructions');by_pc=rows.each_with_index.to_h{|r,i|[r['pc'],i]};by_pc[record['ilen']]=rows.length
      unsafe=unsafe_registers(record,records)
      initial={};initial[0]=self_type if self_type
      states={0=>initial};queue=[0];iterations=0
      until queue.empty?
        index=queue.shift;next if index>=rows.length
        return [] if (iterations+=1)>100_000
        ins=rows[index];a,b,c=ins['args'];out=states[index].dup;kind=nil
        case ins['op']
        when 'ENTER'
          out={};out[0]=self_type if self_type
          spec=ClosureValues::PositionalEntry.decode(a)
          rest=1+spec[:required]+spec[:optional]
          out[rest]='Array' if spec[:rest]==1 && rest<record['nregs']
          slot=1+spec.values_at(:required,:optional,:rest,:post).sum
          out[slot]='Hash' if (spec[:keywords]>0 || spec[:keyword_rest]==1) && slot<record['nregs']
        when 'MOVE' then kind=out[b]
        when 'LOADSELF' then kind=self_type
        when 'GETUPVAR' then kind=upvar_types[[c,b]]
        when 'STRING' then kind='String'
        when 'LOADL'
          entry=record.fetch('pool')[b];kind='Integer' if entry && entry['integer'].is_a?(Integer)
        when 'ARRAY','ARRAY2' then kind='Array'
        when 'HASH' then kind='Hash'
        when 'HASHADD','HASHCAT' then kind='Hash' if out[a]=='Hash'
        when 'ARYPUSH','ARYCAT' then kind='Array' if out[a]=='Array'
        when /\ALOADI/ then kind='Integer'
        end
        if GenericReachability::SENDS.include?(ins['op'])
          plan=rule(record,ins,out,self_type)
          op=ins['core_operation'] || plan&.fetch('operation')
          kind=RETURNS[op]
          kind=out[a+2] if op=='__core_array_set' || op=='__core_hash_set'
          # The call area and scratch registers are not private caller locals.
          prefix=fixed_scope&.preserves_prefix?(record,ins)
          out.select!{|reg,_|reg<a && (prefix || reg<record.fetch('nlocals')) && !unsafe.include?(reg)}
        elsif fixed_scope&.local_update?(record,ins)
          out.select!{|reg,_|reg<record.fetch('nlocals') && reg!=a && !unsafe.include?(reg)}
        elsif NORMAL_BOUNDARIES.include?(ins['op'])
          # Native helpers use the same unpublished outgoing call area. Only
          # preceding caller locals survive; lexical child writers were removed
          # from the domain above, including writers in descendants.
          out.select!{|reg,_|reg<a && reg<record.fetch('nlocals') && !unsafe.include?(reg)}
          out.delete(b) if ins['op']=='RESCUE'
        elsif %w[MOVE LOADSELF STRING ARRAY ARRAY2 LOADL LOADNIL LOADTRUE LOADFALSE BLOCK LAMBDA].include?(ins['op']) || ins['op'].start_with?('LOADI')
          # These allocations/literals only assign A. The generic effect table
          # intentionally does not describe every variable-width literal.
          out.delete(a)
        else
          effect=OpcodeRegisterEffects.describe(record,ins)
          if effect.known && effect.writes.is_a?(Array)
            effect.writes.each{|reg|out.delete(reg)}
          elsif !%w[ENTER JMP JMPIF JMPNOT JMPNIL JMPUW RETURN RETSELF RETNIL RETTRUE RETFALSE BREAK RETURN_BLK STOP NOP].include?(ins['op'])
            out.clear
          end
        end
        out[a]=kind if kind && !unsafe.include?(a)
        out.delete_if{|reg,_|unsafe.include?(reg)}
        edges=cfg.send(:successors,record,index,by_pc);return [] if edges[:error]
        edges.fetch(:indices).each do |dest|
          incoming=out.dup;previous=states[dest]
          joined=previous ? previous.select{|reg,value|incoming[reg]==value} : incoming
          if previous!=joined
            states[dest]=joined;queue << dest unless queue.include?(dest)
          end
        end
      end
      states_out&.replace(states)
      rows.each_with_index.filter_map do |ins,index|
        state=states[index];next unless state
        plan=rule(record,ins,state,self_type)
        plan&.merge('irep'=>record['id'],'pc'=>ins['pc'],'index'=>index)
      end
    rescue StandardError, SystemStackError
      []
    end
    # Escaping blocks can run after their parent returns. A creation-time kind
    # alone is insufficient: require every write in the parent, and every
    # descendant SETUPVAR, to preserve the physical kind for its whole lifetime.
    # This deliberately admits only literal-owned storage, not typed arguments.
    def stable_literal_locals(record,records,fixed_scope:nil)
      candidates={}
      record['instructions'].each do |ins|
        a=ins['args'][0]
        kind={'ARRAY'=>'Array','ARRAY2'=>'Array','STRING'=>'String'}[ins['op']]
        candidates[a]=kind if kind && a.is_a?(Integer) && a>0 && a<record['nlocals']
      end
      unsafe=unsafe_registers(record,records)
      record['instructions'].each do |ins|
        a=ins['args'][0];op=ins['op']
        literal={'ARRAY'=>'Array','ARRAY2'=>'Array','STRING'=>'String'}[op]
        if literal
          candidates.delete(a) if candidates[a]!=literal
        elsif fixed_scope&.local_update?(record,ins)
          candidates.delete(a)
        elsif GenericReachability::SENDS.include?(op) || NORMAL_BOUNDARIES.include?(op)
          candidates.delete_if{|reg,_|!a.is_a?(Integer) || reg>=a}
          candidates.delete(ins['args'][1]) if op=='RESCUE'
        elsif %w[BLOCK LAMBDA].include?(op)
          candidates.delete(a)
        elsif !%w[ENTER JMP JMPIF JMPNOT JMPNIL JMPUW RETURN RETSELF RETNIL RETTRUE RETFALSE BREAK RETURN_BLK STOP NOP].include?(op)
          effect=OpcodeRegisterEffects.describe(record,ins)
          return {} unless effect.known && effect.writes.is_a?(Array)
          effect.writes.each{|reg|candidates.delete(reg)}
        end
      end
      candidates.reject{|reg,_|unsafe.include?(reg)}
    rescue StandardError, SystemStackError
      {}
    end
    def captured_literal_types(records,ids,cfg,fixed_scope:nil)
      parents=Hash.new{|h,k|h[k]=[]};states={};stable={}
      ids.each do |id|
        record=records.fetch(id)
        record['instructions'].each do |ins|
          next unless %w[BLOCK LAMBDA].include?(ins['op'])
          child=record['children'][ins['args'][1]]
          parents[child] << [id,ins['pc']] if child
        end
        stable[id]=stable_literal_locals(record,records,fixed_scope:fixed_scope)
        unless stable[id].empty?
          state={};analyze(record,records:records,cfg:cfg,states_out:state,fixed_scope:fixed_scope)
          states[id]=record['instructions'].each_with_index.to_h{|ins,index|[ins['pc'],state[index]]}
        end
      end
      ids.to_h do |id|
        types={}
        records.fetch(id)['instructions'].each do |ins|
          next unless ins['op']=='GETUPVAR'
          _,reg,depth=ins['args'];next unless depth.is_a?(Integer) && depth>=0 && depth<ids.size
          ancestor=id;creation=nil;valid=true;seen=Set.new
          (depth+1).times do
            edges=parents[ancestor]
            unless edges.one? && seen.add?(ancestor)
              valid=false;break
            end
            ancestor,creation=edges.first
          end
          next unless valid
          kind=stable.dig(ancestor,reg)
          types[[depth,reg]]=kind if kind && states.dig(ancestor,creation,reg)==kind
        end
        [id,types]
      end
    end
    def link!(raw_records,ids:,method_owners:,fixed_definitions:{})
      snapshot=JSON.parse(JSON.generate(raw_records));records=snapshot.to_h{|r|[r['id'],r]}
      cfg=CallableBodyClosure.new('ireps'=>snapshot)
      fixed_scope=FixedCoreCallFrames.issue(records,ids,fixed_definitions)
      captured=captured_literal_types(records,ids,cfg,fixed_scope:fixed_scope)
      plans=ids.flat_map do |id|
        owners=Array(method_owners[id]).uniq
        self_type=owners.one? && TYPES.include?(owners.first) ? owners.first : nil
        analyze(records.fetch(id),records:records,self_type:self_type,cfg:cfg,upvar_types:captured.fetch(id),fixed_scope:fixed_scope)
      end
      raise Unsupported,'fixed core frame source changed during linking' if fixed_scope && !fixed_scope.current?
      raw=raw_records.to_h{|r|[r[:id],r]}
      plans.each do |plan|
        r=raw.fetch(plan['irep']);ins=r[:instructions].fetch(plan['index'])
        operation=plan.fetch('operation');entry=CoreOperations::CATALOG.fetch(operation)
        index=r[:symbols].index(entry[1]) || r[:symbols].length.tap{r[:symbols]<<entry[1]}
        ins[:args][1]=index;ins[:core_operation]=operation
        ins[:core_intrinsic_link]=plan.reject{|k,_|%w[irep pc index operation].include?(k)}
      end
      {'version'=>VERSION,'source_sha256'=>source_digest,'frame_policy'=>fixed_scope&.evidence,'site_count'=>plans.length,
       'sites'=>plans,'interface_conversion_calls_fixed'=>false,'deletion_authority'=>false}
    end
  end
  module GuestCoreIntrinsicLinker
    def install_core(bytes)
      super
      ids={};todo=Array(@installed_core_roots).dup
      until todo.empty?
        id=todo.pop;next if ids[id];ids[id]=true;todo.concat(@rite.records.fetch(id).fetch(:children))
      end
      owners=Hash.new{|h,k|h[k]=[]}
      @installed_core_methods.each{|name,id|owners[id] << name.split('#',2).first}
      @core_fixed_definitions.each_value{|d|owners[d['id']] << d['owner']}
      @core_intrinsic_linkage=CoreIntrinsicLinker.link!(@rite.records,ids:ids.keys,method_owners:owners,fixed_definitions:@core_fixed_definitions)
      self
    end
    def snapshot
      super.merge('core_intrinsic_linkage'=>@core_intrinsic_linkage)
    end
  end
  GuestVM.prepend(GuestCoreIntrinsicLinker)
end
