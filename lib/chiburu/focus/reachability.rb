# frozen_string_literal: true
require 'digest'
require_relative '../features'
require_relative 'residual'
require_relative 'snapshot_dependencies'
require_relative 'type_context'
require_relative 'type_dce'
module FocusReachability
  # Restricted snapshot analysis. Keep storage identities/classes/constants;
  # prune only method registrations and their IREPs. Uncovered cases keep all.
  SENDS=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
  FORBIDDEN=%w[send __send__ public_send method instance_method singleton_method public_method
    methods singleton_methods instance_methods public_methods private_methods protected_methods
    public_instance_methods private_instance_methods protected_instance_methods
    const_get const_set constants remove_const autoload load require eval instance_eval class_eval module_eval
    instance_exec class_exec module_exec define_method define_singleton_method alias_method
    remove_method undef_method include prepend extend private protected public module_function
    attr_reader attr_writer attr_accessor singleton_class to_enum enum_for
    to_sym intern all_symbols instance_variables class_variables global_variables local_variables
    __method__ __callee__].freeze
  MUTATIONS=%w[CLASS MODULE DEF TDEF SDEF ALIAS UNDEF SCLASS SETCONST SETMCNST].freeze
  # Native callback roots for the pinned runtime contract. Changes to runtime
  # or selection logic disable pruning until the contract is reviewed again.
  CALLBACKS=%w[initialize_copy initialize_dup initialize_clone inherited method_added
    singleton_method_added method_removed method_undefined singleton_method_removed
    singleton_method_undefined const_missing method_missing respond_to_missing?
    to_str to_int to_i to_f to_ary to_h to_hash to_proc coerce hash eql?
    == !~ <=> + - * / % ** < <= > >= << >> & | ^ ~ []= each call is_a? raise].freeze
  # These callbacks are only possible when their triggering instruction or
  # method is reachable. Rooting them globally keeps unrelated user methods.
  OPCODE_CALLBACKS={'STRCAT'=>'to_s'}.freeze
  # Native SEND normalization can change the name before the final lookup.
  # These are target hashes from runtime/src/lib.rs, not names from metadata.
  # entries -> to_a normalization is Array-only and only runs without an
  # override; it cannot enter an unrelated user object's to_a method.
  NATIVE_REWRITE_TARGETS=[2642354096,3751997361,297952813,
    2002030311,333158536,2035975748,3842779839].freeze
  # These layouts contain data-dependent names/definition paths not covered by
  # the current graph. Retain everything, even if selection is over-conservative.
  UNSUPPORTED_NATIVE_FLAGS=(%w[op_intern op_method_object
    op_enumerator op_native_alias op_module_include op_module_prepend op_method_visibility_state op_extend op_define_singleton
    op_lexical_reflect_state op_micro_array] + Chiburu::Features::METHOD_LIST_ENTRY_FEATURES).freeze
  # Only these audited instructions overwrite register A alone. All other
  # instructions discard facts, including multi-result APOST and ENTER.
  SINGLE_WRITES=(%w[LOADL LOADI LOADINEG LOADI16 LOADI32 LOADNIL LOADT LOADF
    GETGV GETSV GETIV GETCV GETUPVAR] + (-1..7).map{|n|n==-1 ? 'LOADI__1' : "LOADI_#{n}"}).freeze
  class Facts
    attr_reader :receivers, :literals
    def initialize(receivers={})
      @receivers=receivers;@literals={}
    end
    def clear
      @receivers.clear;@literals.clear
    end
    def forget(a)
      @receivers.delete(a);@literals.delete(a)
    end
    def move(a,b)
      @receivers[a]=@receivers[b];@literals[a]=@literals[b]
    end
    def unknown(op,a)
      SINGLE_WRITES.include?(op) ? forget(a) : clear
    end
  end
  def self.direct_constant(name,scope,classes,constants)
    hash=hash_name(name)
    row=constants.values.find{|c|c[0]==scope&&c[1]==hash}
    return row[2] if row # A non-class value shadows a same-named class too.
    pair=classes.find{|i,c|c[4]==scope&&c[3]==hash}
    pair ? ((pair[0]+1002)<<3)|4 : nil
  end
  def self.source_digest(root)
    generated_runtime=%w[set_init.rs set_methods.rs enumerator_init.rs enumerator_methods.rs method_aliases.rs]
    paths=Dir[File.join(root,'runtime/src/*.rs')].reject{|p|generated_runtime.include?(File.basename(p))}
    paths+=Dir[File.join(root,'runtime/core/*.rb')].reject{|p|File.basename(p)=='iteration-enumerable.rb'}
    paths+=%w[rite.rb type_vm.rb rbs_signatures.rb opcodes.rb features.rb feature_rules.rb operand_features.rb core_selection.rb core.rb core_bytes.rb method_aliases.rb irep_id.rb focus/residual.rb focus/snapshot_dependencies.rb focus/type_context.rb focus/type_dce.rb].map{|p|File.join(root,'lib/chiburu',p)}
    rbs=File.join(root,'sig/chiburu.rbs');paths<<rbs if File.file?(rbs)
    hash=Digest::SHA256.new
    paths.sort.each{|p|hash<<p.delete_prefix(root+'/')<<"\0"<<File.binread(p)<<"\0"}
    hash.hexdigest
  end
  def self.hash_name(s)=s.bytes.reduce(2166136261){|h,b|((h^b)*16777619)&0xffffffff}
  # These names are dispatched by explicit RITE/core calls, not an
  # unconditional native callback. Restrict only proven primitive receivers.
  TYPED_DISPATCH_NAMES=%w[[] === to_a size length].freeze
  PRIMITIVE_OWNERS={integer:0,float:1,string:2,symbol:3,array:4,hash:5,nil:6,
    bool:7,integer_class:0,float_class:1,string_class:2,symbol_class:3,
    array_class:4,hash_class:5,proc_class:9}.freeze
  def self.primitive_dispatch_owners(types)
    types=Array(types).map(&:to_sym)
    return nil if types.empty? || types.any?{|t|!PRIMITIVE_OWNERS.key?(t)}
    types.flat_map{|t|t==:bool ? [0x4007,0x4008] : [0x4000|PRIMITIVE_OWNERS.fetch(t)]}
  end
  def self.run(bytes,fields,runtime,mode: 'constants',irep_id_width: 8)
    raise ArgumentError, 'unknown reachability mode' unless %w[names constants].include?(mode)
    fields=fields.map{|k,i,f,v|[k,i,f,Integer(v)]}
    sentinels=Chiburu::IrepId.sentinels(irep_id_width)
    contract=JSON.parse(File.read(File.join(__dir__,'reachability-contract.json')))
    unless contract['source_sha256']==source_digest(File.expand_path('..',runtime))
      count=fields.select{|k,i,f,v|k==1}.map{|k,i,*|i}.uniq.size
      return {fields:fields,report:{status:'retained',analysis_revision:4,blockers:['runtime/selection contract changed'],methods_before:count,methods_after:count,rows:[],edges:[]}}
    end
    full=FocusResidual.build(bytes,fields,irep_id_width: irep_id_width)
    rite=Chiburu::Rite.new(full[:bytes]);scan=Chiburu::Rite.new(full[:projection])
    meta=full[:fields].select{|k,*|k==0}.to_h{|k,i,f,v|[f,v]}
    grouped=->(kind){full[:fields].select{|k,*|k==kind}.group_by{|k,i,*|i}.to_h{|i,rows|[i,rows.to_h{|k,j,f,v|[f,v]}]}}
    methods=grouped.call(1);classes=grouped.call(2);constants=grouped.call(4);objects=grouped.call(3)
    scopes=full[:fields].select{|k,*|k==5}.to_h{|k,i,f,v|[i,v]}
    labels=rite.records.flat_map{|r|rite.send(:tables,r)[:symbols]}.compact.uniq.to_h{|s|[hash_name(s),s]}
    children={};parent={};walk=nil;walk=->(i){n=i+1;children[i]=[];rite.records[i][:rlen].times{children[i]<<n;parent[n]=i;n=walk.call(n)};n};walk.call(0)
    reasons=Hash.new{|h,k|h[k]=[]};records={};pending=[];blockers=[];edges=[]
    blockers<<'captured mixins/attachments need a full lookup proof' if classes.values.any?{|c|c[1]!=0||c[2]!=0||c[8]!=0||c[9]!=0}
    # ClassKey is u16: 0x8000 is a user singleton and 0x4000 a native owner.
    # The static Regexp runtime only adds Ruby String instance methods to a
    # native owner. All other native overrides and object singletons still block.
    blockers<<'native class/owner lookup needs a separate proof' if classes.values.any?{|c|c[5]!=0}||methods.values.any?{|m|((m[3]&0x4000)!=0&&m[3]!=0x4002)||((m[3]&0xc000)==0&&m[3]>=192)}
    # A same-owner alias points at the captured IREP. Its name is resolved by
    # the normal call graph, while the shared IREP is retained by either name.
    blockers<<'captured aliases need origin/lookup proof' if methods.values.any?{|m|m[3]!=m[6]}
    add_record=nil;add_record=->(i){return if records[i];records[i]=true;pending<<i;if i==0;scan.send(:instructions_for,scan.records[0]).each{|ins|operand=FocusResidual::CHILD_OPERAND[ins[:name]];add_record.call(children[0].fetch(scan.bytes.getbyte(ins[:pc]+operand))) if operand};else;children.fetch(i).each{|c|add_record.call(c)};end}
    mark=->(i,why){reasons[i]<<why unless reasons[i].include?(why);body=methods.fetch(i)[2];add_record.call(body) if body<sentinels.fetch(:host)}
    by_name=->(name,why){h=hash_name(name);methods.each{|i,m|mark.call(i,why) if m[1]==h}}
    # Keep the capture marker as a relocation/validation anchor, not as a call root.
    methods.each{|i,m|mark.call(i,'host binding / focus anchor') if m[2]==sentinels.fetch(:host)||m[2]==meta[0]}
    add_record.call(0)
    proc_mask=(1<<irep_id_width)-1
    full[:fields].each do |k,i,f,v|
      add_record.call((v>>3)&proc_mask) if (k==15||k==17)&&(v&7)==3
    end
    CALLBACKS.each{|n|by_name.call(n,"native callback: #{n}")}
    NATIVE_REWRITE_TARGETS.each{|h|methods.each{|i,m|mark.call(i,"native normalized target: #{h}") if m[1]==h}}
    # Symbols captured before focus can become Symbol#to_proc afterwards.
    # Scan all scalar fields conservatively; some non-Value fields may overretain.
    full[:fields].each do |k,i,f,v|
      next unless k==6 || k==11 || k==15 || k==17 || (k==4&&f==2)
      next unless (v&7)==6 && v!=6
      hash=((v>>3)-1)&0xffffffff
      methods.each{|mi,m|mark.call(mi,"captured Symbol: #{hash}") if m[1]==hash}
    end
    rbs_path=File.join(File.expand_path('..',runtime),'sig/chiburu.rbs')
    rbs=File.file?(rbs_path) ? File.binread(rbs_path) : nil
    typed_context=Chiburu::FocusTypeContext.build(original_bytes:bytes,projection_bytes:full[:projection],state:full[:fields])
    typed_scan=Chiburu::Rite.new(full[:projection],rbs:rbs,type_context:typed_context)
    owners=nil
    type_owner_keys=typed_context.fetch(:type_owner_keys)
    typed_dispatch=->(name,types,why){keys=primitive_dispatch_owners(types)
      if !keys && !Array(types).empty? && Array(types).all?{|type|type_owner_keys.key?(type.to_sym)}
        keys=Array(types).flat_map{|type|type_owner_keys.fetch(type.to_sym).flat_map{|key|owners.call(key)}}
      end
      if keys
      # Primitive receivers can still inherit Object/Kernel Ruby methods.
      keys << 0
      classes.each{|ci,c|keys << ci+1 if c[3]==hash_name('Kernel')&&c[4]==0&&c[7]!=0}
      h=hash_name(name);methods.each{|mi,m|mark.call(mi,why) if m[1]==h&&keys.include?(m[3])}
    else;by_name.call(name,why);end}
    feature_analysis=Chiburu::Features.new(full[:projection],real_host:true,rbs:rbs)
    feature_analysis.extra.merge(FocusSnapshot.dependencies(full[:fields],irep_id_width: irep_id_width))
    flags=feature_analysis.configuration(runtime,host_bridge:true,real_host:true,error_details:true)
    (flags & UNSUPPORTED_NATIVE_FLAGS).each{|f|blockers<<"unsupported native lookup feature: #{f}"}
    core=JSON.parse(File.read(File.join(runtime,'core/iteration-enumerable-calls.json')))
    visited_core={}
    seed_core=->(selected_flags){selected_flags.grep(/\Achiburu_core_/).each do |f|
      next if visited_core[f]
      visited_core[f]=true
      index=f.delete_prefix('chiburu_core_').to_i
      node=core.fetch(index)
      dynamic=node.fetch('symbols') & FORBIDDEN
      # The two Symbol#to_proc adapters dispatch the Symbol itself. Its possible
      # names are rooted above; dynamic Symbol producers cause whole-table fallback.
      dynamic-= ['public_send'] if [43,44].include?(index)
      dynamic.each{|name|blockers<<"internal IREP #{index}: unsupported #{name}"}
      (node.fetch('opcodes') & MUTATIONS).each{|op|blockers<<"internal IREP #{index}: #{op}"}
      node.fetch('symbols').each do |n|
        why="selected internal IREP #{index}: #{n}"
        calls=Array(node['typed_calls']).select{|c|c['method']==n}
        if TYPED_DISPATCH_NAMES.include?(n)&&!calls.empty?
          calls.each{|c|typed_dispatch.call(n,c['receiver'],why)}
        else;by_name.call(n,why);end
      end
    end}
    class_key=->(v){id=(v>>3)-2;(v&7)==4 && (1000...1000+classes.size).cover?(id) ? (id-1000+1)|0x8000 : nil}
    value_key=->(v){key=class_key.call(v);next key if key;id=(v>>3)-2;next nil unless (v&7)==4 && objects.key?(id-2000);objects[id-2000][0]+1}
    const_value=->(name,scope){hash=hash_name(name);candidates=[scope];seen=[];while scope!=0&&!seen.include?(scope);seen<<scope;scope=classes.fetch(scope-1,{}).fetch(4,0);candidates<<scope;end;candidates<<0;candidates.each{|key|value=direct_constant(name,key,classes,constants);break value unless value.nil?};}
    # A known class/module still sees all inherited and mixed-in candidates.
    # Do not assume an override is absent merely because its body is not visited.
    owners=->(key){result=[key,0];classes.each{|i,c|result<<i+1 if c[3]==hash_name('Kernel')&&c[4]==0&&c[7]!=0};base=key&0x3fff;seen=[];until base==0||seen.include?(base);seen<<base;c=classes.fetch(base-1,{});result<<((key&0x8000)|base);result.concat((10..17).map{|f|c.fetch(f,0)});base=c.fetch(6,0);end;result.uniq}
    lookup=->(name,key,why){hash=hash_name(name);candidates=key ? owners.call(key) : nil;methods.each{|i,m|mark.call(i,why) if m[1]==hash&&(!candidates||candidates.include?(m[3]))}}
    loop do
    until pending.empty?
      index=pending.shift;record=scan.records.fetch(index);ins=scan.send(:instructions_for,record);symbols=scan.send(:tables,record)[:symbols]
      typed_calls=typed_scan.typed_calls_for(typed_scan.records.fetch(index)).to_h{|c|[c[:pc],c]}
      # Reuse the existing CFG proof for an unreachable else interval. Missing
      # type annotations alone are not proof: catch handlers also lack them.
      dead_pcs=[]
      if typed_context[:closed_world]
        typed_scan.branch_outcomes.each do |(position,pc),outcome|
          next unless position==record[:position]
          producer=Chiburu::FocusTypeDCE.producer_pc_from(outcome[:condition_origin])
          call=typed_calls[producer]
          next unless call && %w[is_a? kind_of? instance_of?].include?(call[:method])
          next if methods.values.any?{|m|m[1]==hash_name(call[:method])}
          next unless primitive_dispatch_owners(call[:receiver])
          dead_pcs.concat(Chiburu::FocusTypeDCE.dead_else_slice(typed_scan,typed_scan.records.fetch(index),ins,pc,outcome))
        end
      end
      proxy=scan.dup;proxy.instance_variable_set(:@records,[record]);proxy.instance_variable_set(:@calls,nil);calls=proxy.calls.each
      owner_index=index
      owner_index=parent.fetch(owner_index,0) while owner_index!=0&&!methods.values.any?{|m|m[2]==owner_index}
      owner_keys=methods.values.select{|m|m[2]==owner_index}.map{|m|m[3]}.uniq
      self_key=owner_keys.size==1 && (owner_keys[0]&0x8000)!=0 && classes.fetch((owner_keys[0]&0x3fff)-1,{}).fetch(7,0)==1 ? owner_keys[0] : nil
      facts=Facts.new(index==0 ? full[:fields].select{|k,*|k==6}.to_h{|k,i,f,v|[i,value_key.call(v)]} : {});regs=facts.receivers
      joins=ins.filter_map{|i|next unless i[:name].start_with?('JMP');width=Chiburu::LENGTHS[scan.bytes.getbyte(i[:pc])];i[:pc]+width+scan.slice(i[:pc]+width-2,2).unpack1('s>')}
      record[:clen].times{|i|joins.concat(scan.slice(record[:code]+record[:ilen]+i*13,13).unpack('CNNN').drop(1).map{|pc|record[:code]+pc})}
      ins.each do |i|
        op=i[:name];pc=i[:pc];a=scan.bytes.getbyte(pc+1);b=scan.bytes.getbyte(pc+2)
        if dead_pcs.include?(pc)
          calls.next if SENDS.include?(op)
          facts.clear
          next
        end
        facts.clear if joins.include?(pc)
        if (callback=OPCODE_CALLBACKS[op])
          by_name.call(callback,"reachable #{op} callback: #{callback}")
        end
        blockers<<"IREP #{index}: #{op}" if MUTATIONS.include?(op)||op.start_with?('EXT')||%w[INTERN SYMBOL SUPER].include?(op)
        if %w[GETIDX GETIDX0].include?(op)
          typed_dispatch.call('[]',typed_calls.dig(pc,:receiver),"reachable #{op} from IREP #{index}")
        end
        if SENDS.include?(op)
          call=calls.next;name=call[:method];key=mode=='constants' ? (op.start_with?('SSEND') ? self_key : regs[a]) : nil
          vm_backref=%w[__chiburu_backref_get __chiburu_backref_set].include?(name)
          blockers<<"IREP #{index}: #{name}" if FORBIDDEN.include?(name)||(!vm_backref&&name.start_with?('__chiburu_','__vm_'))
          if Chiburu::Rite::NAMED_METHOD_LOOKUPS.include?(name)
            if facts.literals[a+1];by_name.call(facts.literals[a+1],"literal reflection from #{index}")
            else;blockers<<"IREP #{index}: unresolved #{name}";end
          end
          receiver_types=typed_calls.dig(pc,:receiver)
          if key.nil?&&(TYPED_DISPATCH_NAMES.include?(name)||Array(receiver_types).any?{|type|type_owner_keys.key?(type.to_sym)})
            typed_dispatch.call(name,typed_calls.dig(pc,:receiver),"typed call from IREP #{index}: #{name}")
          else
            lookup.call(name,key,"call from IREP #{index}: #{name}, owner=#{key||'unknown'}")
          end
          by_name.call('=~',"reachable !~ callback from IREP #{index}") if name=='!~'
          if name=='new'
            lookup.call('initialize',key ? key&0x3fff : nil,"constructor from IREP #{index}")
          end
          edges<<{irep:index,pc:pc-record[:code],name:name,owner:key}
          facts.clear
          regs[a]=key&0x3fff if name=='new'&&key&&(key&0x8000)!=0 && !methods.values.any?{|m|m[1]==hash_name('new')}
        elsif op=='MOVE'
          facts.move(a,b)
        elsif op=='LOADSELF'
          facts.forget(a);regs[a]=self_key
        elsif op=='GETCONST'
          facts.forget(a);value=const_value.call(symbols[b],scopes.fetch(index,0));regs[a]=value.is_a?(Integer) ? class_key.call(value) : nil
        elsif op=='GETMCNST'
          value=regs[a]&&regs[a]>=128 ? direct_constant(symbols[b],regs[a]&127,classes,constants) : nil
          facts.forget(a);regs[a]=value ? class_key.call(value) : nil
        elsif op=='LOADSYM'||op=='STRING'
          facts.forget(a)
          literal=op=='LOADSYM' ? symbols[b] : scan.send(:tables,record)[:pool][b]
          facts.literals[a]=literal if literal.is_a?(String)
          by_name.call(literal,"literal symbol in IREP #{index}") if op=='LOADSYM'
        elsif op.start_with?('JMP')
          facts.clear
        else
          facts.unknown(op,a)
        end
      end
    end
    # Select internal roots from the currently reachable methods, not from all
    # pre-focus definitions. Repeat when a core call exposes another Ruby body.
    selected_indices=reasons.keys.sort.each_with_index.to_h
    selected_fields=fields.filter_map{|k,i,f,v|next if k==1&&!selected_indices.key?(i);[k,k==1 ? selected_indices.fetch(i) : i,f,v]}
    selected=FocusResidual.build(bytes,selected_fields,irep_id_width:irep_id_width)
    context=Chiburu::FocusTypeContext.build(original_bytes:bytes,projection_bytes:selected[:projection],state:selected[:fields])
    reachable_features=Chiburu::Features.new(selected[:projection],real_host:true,rbs:rbs,type_context:context)
    reachable_features.extra.merge(FocusSnapshot.dependencies(selected[:fields],irep_id_width:irep_id_width))
    seed_core.call(reachable_features.configuration(runtime,host_bridge:true,real_host:true,error_details:true))
    break if pending.empty?
    end
    if blockers.any?
      methods.each{|i,m|reasons[i]<<'conservative fallback: unsupported dynamic behavior'}
    end
    retained=reasons.keys.sort;renumber=retained.each_with_index.to_h
    filtered=fields.filter_map{|k,i,f,v|next if k==1&&!renumber.key?(i);[k,k==1 ? renumber.fetch(i) : i,f,v]}
    rows=methods.map{|i,m|{index:i,name:labels[m[1]]||"hash:#{m[1]}",owner:m[3],irep:m[2],retained:retained.include?(i),reasons:reasons[i]}}
    {fields:filtered,report:{status:blockers.empty? ? 'pruned' : 'retained',analysis_revision:4,mode:mode,blockers:blockers.uniq,methods_before:methods.size,methods_after:retained.size,rows:rows,edges:edges}}
  end
end
