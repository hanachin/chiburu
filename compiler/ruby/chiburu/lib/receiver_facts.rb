# frozen_string_literal: true
require_relative 'analysis_fact'
require_relative 'native_equality'
require_relative 'receiver_array_facts'
require_relative 'receiver_block_facts'
require_relative 'core_return_facts'
require_relative 'receiver_liveness'
module ChiburuPrototype
  # AnalysisFact carries class/object candidates, completion and causes.
  # No sampled calls enter this analysis; legacy values are export/input only.
  class ReceiverFacts
    include ReceiverArrayFacts
    include ReceiverBlockFacts
    include CoreReturnFacts
    include ReceiverLiveness
    # Legacy pending marker for public test inputs and manifest compatibility.
    PENDING = [{'class'=>'pending','kind'=>'analysis-pending'}].map(&:freeze).freeze
    LIMIT = 128
    attr_reader :manifest
    def initialize(snapshot, baseline, entry, step_budget: nil)
      @snapshot=snapshot; @baseline=baseline; @entry=entry
      @step_budget=step_budget;@analysis_steps=0;@host_hash_mutated=false
      @records=snapshot['ireps'].to_h{|r|[r['id'],r]}
      @instruction_owners=@records.values.flat_map{|r|r['instructions'].map{|ins|[ins.object_id,r['id']]}}.to_h
      @objects=snapshot['objects'].to_h{|o|[o['id'],o]}
      @methods=snapshot['methods']; @by_name=@methods.group_by{|name,_|name.split('#',2).last}
      @root=@objects.fetch(snapshot['root_app_id'])
      # Native traversal can call element methods only on values which can
      # enter this closed guest. Include saved values, Host input kinds and
      # every referenced class (including aliases stored as ClassRef values).
      # Definitions alone do not make their instances reachable.
      @callback_classes=(%w[Object Class Module Comparable Enumerable Kernel Integer String Array Hash Float Symbol NilClass TrueClass FalseClass Proc Enumerator Exception StandardError RuntimeError ArgumentError TypeError NoMethodError IndexError KeyError RangeError StopIteration] +
        snapshot['objects'].flat_map{|o|[o['class'],o['name']]}).compact.uniq
      @has_dynamic=baseline.any?{|id|r=@records.fetch(id);r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && GenericReachability::DYNAMIC_SENDS.include?(r['symbols'][i['args'][1]])}}
      # Seed the external call with the saved root. Internal calls join their
      # receivers/arguments back into this entry and can widen it to unknown.
      @exact_entry=@methods.values.count(entry)==1 && !snapshot['objects'].any?{|o|o['kind']=='Closure' && o['irep']==entry}
      initialize_array_facts
      @block_inputs={};@block_captures={}
    end
    def atom(name,kind='instance',object_id=nil)
      h={'class'=>name,'kind'=>kind};h['object_id']=object_id if object_id; AnalysisFact.known([h])
    end
    def fact(value)
      if value.is_a?(Hash) && value.key?('ref')
        o=@objects[value['ref']];return unknown('missing-snapshot-object') unless o
        if o['kind']=='ClassRef'
          name=o['name']
          # A ClassRef remains a class object even when this snapshot has no
          # materialized singleton-class row. Dispatch can then fall through
          # to Class's instance methods (for example Class#new).
          return name && @snapshot.fetch('classes',{}).key?(name) ? atom(name,'class',o['id']) : unknown('missing-classref-class')
        end
        name=o['class'] || (%w[String Array Hash].include?(o['kind']) ? o['kind'] : %w[Closure NativeProc].include?(o['kind']) ? 'Proc' : o['kind']=='Enumerator' ? 'Enumerator' : nil)
        result=name ? atom(name,'instance',o['id']) : unknown('unsupported-snapshot-kind')
        result=AnalysisFact.known([{'class'=>'Array','kind'=>'instance','object_id'=>o['id'],'array_token'=>"saved:#{o['id']}"}]) if o['kind']=='Array' && !o['class']
        if o['kind']=='Enumerator'
          receiver=o.fetch('receiver')
          nested=receiver.is_a?(Hash) && @objects[receiver['ref']]&.fetch('kind')=='Enumerator'
          # Descriptors can reference one another. Do not recursively unfold
          # them; nested/cyclic dispatch keeps the complete callback catalog.
          underlying=nested ? atom('Enumerator','instance',receiver['ref']) : fact(receiver)
          if types(underlying)
            result=AnalysisFact.known([{'class'=>'Enumerator','kind'=>'instance','object_id'=>o['id'],'enum_receiver'=>types(underlying),'enum_methods'=>[o.fetch('method')],'enum_arguments'=>types(array_value("enum-arguments:#{o['id']}",o.fetch('arguments',[]).map{|arg|fact(arg)}.reduce(atom('NilClass')){|x,y|union(x,y)},fields: o.fetch('arguments',[]).map{|arg|fact(arg)}))}])
          end
        end
        if o['method_value'].is_a?(Hash)
          descriptor=o['method_value']
          result=domain(result).project do |values|
            AnalysisFact.known(values.map do |value|
              value.merge('method_value_id'=>o['id'],'method_irep'=>descriptor['irep'],
                'method_bound'=>!!descriptor['bound'],'method_owner'=>descriptor['owner'],
                'method_selector'=>descriptor['selector'],
                'method_receiver_types'=>descriptor['bound'] ? types(fact(descriptor['receiver'])) : nil)
            end)
          end
        end
        if o['kind']=='String' && o['frozen']
          text=[o.fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8)
          result=AnalysisFact.known([{'class'=>'String','kind'=>'instance','object_id'=>o['id'],'literal'=>text}]) if text.valid_encoding?
        end
        result
      elsif value.is_a?(Hash) && value.keys==['symbol'] && value['symbol'].is_a?(Integer)
        name=@snapshot.fetch('symbols',[]).find{|entry|entry['id']==value['symbol']}&.fetch('name',nil)
        name ? AnalysisFact.known([{'class'=>'Symbol','kind'=>'instance','literal'=>name}]) : unknown('missing-snapshot-symbol')
      elsif value.is_a?(Integer); atom('Integer')
      elsif value.nil?; atom('NilClass')
      elsif value==true; atom('TrueClass')
      elsif value==false; atom('FalseClass')
      else; unknown('unsupported-snapshot-value')
      end
    end
    def unknown(cause) = AnalysisFact.unknown(cause)
    def bottom = AnalysisFact.known([])
    def domain(value,dependency: 'receiver-input',cause: 'missing-reached-slot')
      return value if value.is_a?(AnalysisFact)
      AnalysisFact.from_receiver(value,pending_marker: PENDING,dependency: dependency,unknown_cause: cause)
    end
    def types(value) = domain(value).values
    # Waiting without a seed differs from a finite lower approximation.
    def pending?(value) = domain(value).pending? && types(value)==[]
    def union(left,right) = domain(left).join(domain(right))
    def join_regs(left,right)
      return right.transform_values{|value|domain(value)} unless left
      (left.keys|right.keys).to_h{|key|[key,union(left.fetch(key){unknown('missing-reached-slot')},right.fetch(key){unknown('missing-reached-slot')})]}
    end
    # Diagnostic causes do not change transfer functions or call targets.
    # Re-enqueuing only for cause propagation makes large loop CFGs quadratic.
    def same_flow_state?(left,right)
      left && left.keys.sort==right.keys.sort && left.all? do |key,value|
        other=right.fetch(key)
        [value.values,value.complete,value.dependencies]==[other.values,other.complete,other.dependencies]
      end
    end
    def tree(value,flow: false)
      case value
      when AnalysisFact
        flow ? value.manifest : value.unknown? ? nil : pending?(value) ? PENDING : value.values
      when Hash;value.transform_values{|item|tree(item,flow: flow)}
      when Array;value.map{|item|tree(item,flow: flow)}
      else;value
      end
    end
    def lookup(name,method,seen=[])
      return if !name || seen.include?(name)
      seen=seen+[name];klass=@snapshot['classes'][name] || {}
      klass.fetch('prepends',[]).each do |owner|
        key=lookup(owner,method,seen);return key if key
      end
      key=name+'#'+method;return key if @methods.key?(key)
      return nil if NativeEquality::OWNERS.fetch(method,[]).include?(name)
      klass.fetch('includes',[]).each do |owner|
        key=lookup(owner,method,seen);return key if key
      end
      parent=@snapshot['classes'].find{|_,c|c['id']==klass['super']}&.first
      lookup(parent,method,seen)
    end
    def writes(ids)
      ids.flat_map{|id|r=@records.fetch(id);r['instructions'].filter_map{|i|r['symbols'][i['args'][1]] if i['op']=='SETIV'}}.uniq.sort
    end
    def initial(id,roots)
      return {0=>(@exact_entry ? fact({'ref'=>@root['id']}) : unknown('imprecise-root-self')),1=>AnalysisFact.known([{'class'=>'Hash','kind'=>'instance','host_string_keys'=>true}])} if id==@entry
      {} if roots.include?(id)
    end
    def read_instance_ivar_fact(receiver, name)
      object=@objects[receiver['object_id']]
      object ? fact(object.fetch('ivars',{}).fetch(name,nil)) : unknown('unmodeled-object-initial-state')
    end
    def ivar_owner(receiver)
      dispatch_class(receiver)
    end
    def constant_fact(name)
      return fact(@snapshot['scalar_constants'][name]) if @snapshot.fetch('scalar_constants',{}).key?(name)
      @snapshot['classes'].key?(name) ? atom(name,'class') : unknown('unknown-constant')
    end
    def native_callback_target_classes(receiver, method, callback)
      @callback_classes
    end
    def method_invocation_edges(receiver, method, arguments)
      []
    end
    # Additional call-site metadata is kept in one hook so invocation-aware
    # experiments can bind argc and the actual attached block without changing
    # legacy method_invocation_edges implementations.
    def invocation_binding(receiver, method, arguments, count:, block:, instruction:, record:)
      method_invocation_edges(receiver, method, arguments)
    end
    # Native-to-Ruby callback edges share the invocation boundary while the
    # default deliberately preserves the historical empty-entry behavior.
    # Experiments may override this with proved callback inputs. `site` is the
    # actual call instruction and `callback_role` is the callback selector.
    def native_callback_binding(receiver, method, arguments, count:, block:, instruction:, record:, callback_role:, target:)
      {}
    end
    def native_callback_targets(receiver, method, arguments, count:, block:, instruction:, record:, callback_role:, proposed:)
      proposed
    end
    # Optional direct edge for native callbacks whose target is an arbitrary
    # closure IREP rather than a method-table selector (for example Hash#each).
    # nil keeps the historical catalog-based callback path unchanged.
    def native_callback_invocations(receiver, method, arguments, count:, block:, instruction:, record:)
      nil
    end
    # Optional control-flow contract for a native call. The default keeps the
    # historical return/CFG behavior; experiments may return a structured
    # outcome with normal, throws, pending, and stop_normal fields.
    def native_control_outcome(receiver, method, arguments, count:, block:, instruction:, record:, targets:, callback_targets:, block_targets:, direct_targets:, normal_result:)
      nil
    end
    def preserve_bottom_normal_return? = false
    def native_hash_allocation(record,instruction)
      atom('Hash')
    end
    def native_hash_observe_call(receiver,method,arguments,record:,instruction:)
      nil
    end
    def native_hash_escape(value)
      nil
    end
    def native_hash_capture_escape(child, capture, record:, instruction:)
      capture.each_value { |value| native_hash_escape(value) }
      nil
    end
    def invocation_block_value(child, op, instruction: nil)
      block_value(child)
    end
    def invocation_block_fact(instruction, regs, count:, dynamic:, overridden:)
      op=instruction['op'];a=instruction['args'][0]
      return regs.fetch(a+count+1+(dynamic && !overridden ? 1 : 0)){unknown('missing-call-block')} if %w[SENDB SSENDB].include?(op) && count
      return unknown('unmodeled-call-block') if %w[SENDB SSENDB].include?(op)
      atom('NilClass')
    end
    def bounded?(receiver,method)
      types(receiver) && !types(receiver).empty? && types(receiver).all? do |f|
        @snapshot['classes'].key?(f['class']) && (f['kind']!='class' || method=='new' || @snapshot['classes'].key?("SingletonClass:#{f['class']}"))
      end
    end
    def dispatch_class(f,method=nil)
      return f['class'] unless f['kind']=='class'
      singleton="SingletonClass:#{f['class']}"
      return singleton if method && method!='new' && @snapshot['classes'].key?(singleton)
      'Class'
    end
    def collection_class?(name)
      seen=[]
      while name && !seen.include?(name)
        return true if %w[Array Hash].include?(name)
        seen<<name;parent=@snapshot['classes'].dig(name,'super')
        name=@snapshot['classes'].find{|_,c|c['id']==parent}&.first
      end
      false
    end
    def callback_owner_classes
      return @callback_owner_cache if @callback_owner_seed==@callback_classes
      @callback_owner_seed=@callback_classes.dup
      owners=@callback_classes.dup
      queue=owners.dup
      until queue.empty?
        name=queue.shift;klass=@snapshot['classes'][name];next unless klass
        parent=@snapshot['classes'].find{|_,c|c['id']==klass['super']}&.first
        ([parent]+klass.fetch('includes',[])+klass.fetch('prepends',[])).compact.each do |ancestor|
          next if owners.include?(ancestor)
          owners<<ancestor;queue<<ancestor
        end
      end
      @callback_owner_cache=owners
    end
    def select_targets(receiver,method)
      return [] if pending?(receiver)
      if GenericReachability::DYNAMIC_SENDS.include?(method)
        return @methods.keys unless bounded?(receiver,method)
        return types(receiver).flat_map{|f|@by_name.keys.filter_map{|name|lookup(dispatch_class(f),name)}}.uniq.sort
      end
      unless bounded?(receiver,method)
        return (@by_name[method]||[]).map(&:first).select do |key|
          owner=key.split('#',2).first
          callback_owner_classes.include?(owner) || (owner.start_with?('SingletonClass:') && @callback_classes.include?(owner.delete_prefix('SingletonClass:')))
        end
      end
      types(receiver).filter_map{|f|lookup(dispatch_class(f,method),method)}.uniq.sort
    end
    def dynamic_names(value)
      candidates=types(value)
      return nil unless candidates && !candidates.empty? && candidates.all?{|f|%w[Symbol String].include?(f['class']) && f['literal'].is_a?(String)}
      candidates.map{|f|f['literal']}.uniq.sort
    end
    def forget_transient_names(value)
      domain(value).project do |values|
        AnalysisFact.known(values.map{|f|f['transient_literal'] ? f.reject{|key,_|%w[literal transient_literal].include?(key)} : f})
      end
    end
    def argc(i,record)
      op=i['op'];a,b,c=i['args']
      if GenericReachability::SENDS.include?(op) && GenericReachability::DYNAMIC_SENDS.include?(record.dig('symbols',b))
        return c && c>=1 && c<15 ? c-1 : nil
      end
      return b if op=='BLKCALL' && b && b<15
      return 0 if %w[ARYCAT ARYSPLAT SEND0 SSEND0].include?(op)
      return c if GenericReachability::SENDS.include?(op) && c && c<15
      return 1 if %w[ADDI ADDILV SUBI SUBILV].include?(op)
      return 2 if op=='SETIDX'
      return 1 if GenericReachability::IMPLICIT.key?(op) && !%w[BLKCALL SETIDX].include?(op)
      nil
    end
    def call_arguments(i,regs,count,shift: 0)
      return {} unless count
      op=i['op'];a=i['args'][0]
      return {1=>AnalysisFact.known([{'class'=>'Integer','kind'=>'instance','integer_literal'=>0}])} if op=='GETIDX0'
      return {1=>atom('Integer')} if %w[ADDI ADDILV SUBI SUBILV].include?(op)
      (1..count).to_h{|p|[p,forget_transient_names(regs.fetch(a+p+shift){unknown('missing-call-argument')})]}
    end
    def simple_entry?(r,n)
      enter=r['instructions'].first
      enter && enter['op']=='ENTER' && n && enter['args'][0]==(n<<18) && r.fetch('catch_handlers',[]).empty?
    end
    def rest_entry?(r)
      spec=r['instructions'].first&.dig('args',0)
      r['instructions'].first&.fetch('op')=='ENTER' && spec && (spec & (1<<12))!=0 && (spec & ~((31<<18)|(1<<12)))==0
    end
    def optional_entry?(r)
      spec=r['instructions'].first&.dig('args',0)
      return false unless r['instructions'].first&.fetch('op')=='ENTER' && spec
      optional=(spec>>13)&31
      # Rest/post/keyword/block layouts remain opaque. Every optional argc
      # dispatch is an actual RITE JMP; analyze all of its alternatives.
      optional>0 && (spec & ~((31<<18)|(31<<13)))==0 &&
        r['instructions'][1,optional+1]&.length==optional+1 &&
        r['instructions'][1,optional+1].all?{|i|i['op']=='JMP'}
    end
    # Entry parser hook for invocation-sensitive subclasses. The default is
    # the exact legacy receiver-analysis contract.
    def entry_layout_supported?(r)
      spec=r['instructions'].first&.dig('args',0) || 0
      simple_entry?(r,spec>>18) || optional_entry?(r) || rest_entry?(r)
    end
    def successors(r,index)
      i=r['instructions'][index];op=i['op'];a,b=i['args']
      return (1..(((a>>13)&31)+1)).to_a if op=='ENTER' && optional_entry?(r)
      return [] if %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP].include?(op)
      next_pc=r['instructions'][index+1]&.fetch('pc') || r['ilen']
      if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op)
        raw=%w[JMP JMPUW].include?(op) ? a : b
        target=next_pc+(raw>=32768 ? raw-65536 : raw)
        pcs=%w[JMP JMPUW].include?(op) ? [target] : [next_pc,target]
        pcs.filter_map{|pc|r['instructions'].index{|x|x['pc']==pc}}.uniq
      else
        index+1<r['instructions'].length ? [index+1] : []
      end
    end
    # Native Enumerator sends use its descriptor's receiver, not the
    # Enumerator itself. Unknown descriptors keep the closed catalog.
    def enum_call_bindings(receiver,method,block_fact: nil,returns: {})
      return nil unless %w[each to_a entries next next_values peek peek_values].include?(method)
      values=types(receiver)
      return nil unless values && !values.empty?
      enumerators=values.select{|f|f['class']=='Enumerator'}
      return nil if enumerators.empty? || !enumerators.all?{|f|f['enum_receiver'] && f['enum_methods'] && !lookup(dispatch_class(f),method)}
      return nil if enumerators.any?{|f|f['enum_receiver'].any?{|bound|bound['class']=='Enumerator'}}
      calls=[]
      enumerators.each do |descriptor|
        underlying=forget_transient_names(AnalysisFact.known(descriptor.fetch('enum_receiver')))
        descriptor.fetch('enum_methods').each do |target|
          probe=%w[next next_values peek peek_values].include?(method) && types(underlying).all?{|f|%w[Array String].include?(f['class'])}
          block=method=='each' ? block_fact || unknown('unmodeled-enumerator-block') : probe ? atom('NilClass') : atom('Proc')
          incoming={0=>underlying,-1=>block}
          argument_values=descriptor['enum_arguments']
          fields=argument_values&.length==1 && @array_fields[argument_values.first['array_token']]
          if fields.is_a?(Hash)
            incoming.merge!(fields.to_h{|slot,value|[slot+1,value]});incoming[-3]=integer_constant(fields.length)
            select_targets(underlying,target).each{|key|complete_optional_slots(@records.fetch(@methods.fetch(key)),incoming,fields.length)}
          end
          calls<<[target,underlying,incoming]
          %w[keys values size].each{|name|calls<<[name,underlying,{0=>underlying}]}
          if %w[next next_values peek peek_values].include?(method)
            state=atom('NilClass')
            select_targets(underlying,'__array_enum_step').each do |key|
              id=@methods.fetch(key)
              pair=returns.fetch(id){AnalysisFact.pending("return:#{id}")}
              state=union(state,array_field(pair,1))
            end
            calls<<['__array_enum_step',underlying,{0=>underlying,1=>AnalysisFact.known([{'class'=>'Symbol','kind'=>'instance','literal'=>target}]),2=>(descriptor['enum_arguments'] ? AnalysisFact.known(descriptor['enum_arguments']) : atom('Array')),3=>state,-3=>integer_constant(3)}]
          end
        end
      end
      values.select{|f|f['class']=='Hash' && method=='each' && !lookup(dispatch_class(f),method)}.each do |f|
        bound=AnalysisFact.known([f])
        %w[keys values size].each{|name|calls<<[name,bound,{0=>bound}]}
      end
      if %w[each to_a entries].include?(method)
        callback=method=='each' ? block_fact || unknown('unmodeled-enumerator-block') : atom('Proc')
        calls<<['call',callback,{0=>callback}]
      end
      calls
    end
    def native_result(receiver,method,i,regs)
      return domain(receiver) if pending?(receiver)
      # This native conversion validates its result, regardless of input
      # class. Saved Ruby overrides must retain their own return summaries.
      return atom('Integer') if method=='__to_int' && select_targets(receiver,method).empty?
      return atom('String') if method=='__to_str' && select_targets(receiver,method).empty?
      return unknown('unbounded-native-receiver') unless bounded?(receiver,method)
      if %w[__to_str __to_int].include?(method)
        return types(receiver).map{|f|lookup(dispatch_class(f),method) ? bottom : atom(method=='__to_str' ? 'String' : 'Integer')}.reduce(bottom){|a,b|union(a,b)}
      end
      results=types(receiver).map do |f|
        return unknown('ruby-native-mixed-owner') if lookup(dispatch_class(f),method)
        if method=='nil?';atom(f['class']=='NilClass' ? 'TrueClass' : 'FalseClass')
        elsif %w[NilClass TrueClass FalseClass].include?(f['class']) && %w[+ - < <= > >=].include?(method); bottom
        elsif f['class']=='Symbol' && method=='=='
          other=types(regs[i['args'][0]+1]);names=other && other.all?{|x|x['class']=='Symbol' && x['literal']} && f['literal']
          names ? AnalysisFact.known(other.map{|x|{'class'=>x['literal']==f['literal'] ? 'TrueClass' : 'FalseClass','kind'=>'instance'}}) : union(atom('TrueClass'),atom('FalseClass'))
        elsif f['class']=='String' && %w[__string_length __string_bytesize].include?(method);atom('Integer')
        elsif f['class']=='String' && %w[__string_codepoint __string_byte].include?(method);union(atom('Integer'),atom('NilClass'))
        elsif f['class']=='String' && %w[__string_char_slice __string_slice].include?(method);union(atom('String'),atom('NilClass'))
        elsif f['class']=='String' && %w[__string_binary_copy __string_mutable __string_replace __string_add __string_chr].include?(method);atom('String')
        elsif f['class']=='String' && %w[__vm_base64_encode __vm_base64_encode_lines].include?(method);atom('String')
        elsif f['class']=='String' && method=='__vm_base64_decode_text';atom('String')
        elsif f['class']=='String' && method=='__vm_base64_decode_end';atom('Integer')
        elsif f['class']=='String' && method=='__vm_unpack_integer';atom('Integer')
        elsif f['class']=='Integer' && method=='__vm_pack_integer';atom('String')
        elsif f['class']=='String' && method=='__vm_unpack_float';atom('Float')
        elsif %w[Integer Float].include?(f['class']) && method=='__vm_pack_float';atom('String')
        elsif f['class']=='Integer' && method=='chr';atom('String')
        elsif f['class']=='Integer' && %w[& | ^ ~ << >> to_i to_int].include?(method);atom('Integer')
        elsif %w[Integer Float].include?(f['class']) && %w[< <= > >= == != eql? ===].include?(method);union(atom('TrueClass'),atom('FalseClass'))
        elsif %w[NilClass TrueClass FalseClass].include?(f['class']) && %w[chr < <= > >= - * / % << >>].include?(method) && !@by_name.key?('method_missing');bottom
        elsif f['kind']=='class' && method=='new'; atom(f['class'])
        elsif f['class']=='Integer' && %w[+ - * / %].include?(method)
          immediate=%w[ADDI ADDILV SUBI SUBILV].include?(i['op'])
          other=regs[i['args'][0]+1]
          immediate || (types(other) && types(other).all?{|x|x['class']=='Integer'}) ? atom('Integer') : unknown('unmodeled-numeric-operand')
        elsif collection_class?(f['class']) && f['class']!='Hash' && method=='+'; atom('Array')
        elsif method=='to_enum'
          names=i['args'][2]==0 ? ['each'] : dynamic_names(regs[i['args'][0]+1])
          targets=names || (NativeValues::ENUM_METHODS+@by_name.keys).uniq
          count=i['args'][2];arguments=count && count<15 ? (2..count).map{|offset|regs.fetch(i['args'][0]+offset){unknown('missing-enumerator-argument')}} : nil
          descriptor={'class'=>'Enumerator','kind'=>'instance','enum_receiver'=>types(forget_transient_names(AnalysisFact.known([f]))),'enum_methods'=>targets}
          descriptor['enum_arguments']=types(array_value("enum-arguments:#{(@instruction_owners[i.object_id] || 'external')}:#{i['pc']}",arguments.reduce(atom('NilClass')){|x,y|union(x,y)},fields: arguments)) if arguments
          AnalysisFact.known([descriptor])
        elsif f['class']=='Enumerator' && %w[to_a entries].include?(method); atom('Array')
        elsif f['class']=='Enumerator' && method=='rewind'; AnalysisFact.known([f])
        elsif f['class']=='Array' && %w[length size].include?(method); atom('Integer')
        elsif f['class']=='Array' && method=='hash'; atom('Integer')
        elsif f['class']=='Array' && %w[join inspect to_s].include?(method); atom('String')
        elsif f['class']=='Integer' && method=='to_int'; atom('Integer')
        elsif %w[Integer String].include?(f['class']) && method=='to_s'; atom('String')
        else; unknown('missing-native-contract')
        end
      end
      results.reduce(bottom){|left,right|union(left,right)}
    end
    # A method CFG worklist. Plain optional arguments and read-only captures
    # retain facts; unmodeled catch/rest/rebinding boundaries widen.
    def analyze(r,entry,returns,written)
      safe=r.fetch('catch_handlers',[]).empty? && entry_layout_supported?(r)
      live_inputs=live_fact_inputs(r)
      entry=entry.transform_values{|value|domain(value)}
      states={0=>entry.dup};alias_states={0=>[]};queue=[0];sites={};calls={};captured_entries={};write_types={};ret=bottom;updates=0;terminal_paths={}
      # Handlers and optional prologues cannot be treated as plain CFG edges.
      unless safe
        r['instructions'].each_index{|n|states[n]={};queue<<n};queue.uniq!
      end
      until queue.empty?
        n=queue.shift;i=r['instructions'][n];next unless i
        @analysis_steps+=1
        raise 'receiver reflection refinement work limit' if @step_budget && @analysis_steps>@step_budget
        regs=states.fetch(n).dup;aliases=alias_states.fetch(n,[]).dup;op=i['op'];a,b=i['args'];self_value=entry.fetch(0){unknown('missing-entry-self')};outcome=nil
        # Discover class references from reached bodies, not the entire core catalog.
        # This set only grows; every new class forces another analysis round.
        @callback_classes |= ['Range'] if %w[RANGE_INC RANGE_EXC].include?(op)
        if %w[GETCONST GETMCNST].include?(op)
          name=r['symbols'][b];@callback_classes |= @snapshot['classes'].keys.select{|klass|klass==name || klass.end_with?('::'+name)}
        end
        method=GenericReachability::SENDS.include?(op) ? r['symbols'][b] : GenericReachability::IMPLICIT[op]
        @current_instruction_context={'irep'=>r['id'],'pc'=>i['pc'],'op'=>op,'method'=>method}
        if %w[[]= store replace merge! update default= default_proc= compare_by_identity].include?(method)
          mutation_receiver=regs.fetch(a){unknown('missing-mutation-receiver')}
          @host_hash_mutated=true unless types(mutation_receiver)&.all?{|f|f['class']!='Hash'}
        end
        if op=='ENTER' && optional_entry?(r) && types(entry[-3])&.all?{|f|f['integer_literal'].is_a?(Integer)}
          counts=types(entry[-3]).map{|f|f['integer_literal']}
          mandatory=(a>>18)&31;optional=(a>>13)&31
          if counts.all?{|c|c.between?(mandatory,mandatory+optional)}
            counts.map{|c|1+c-mandatory}.uniq.each do |dest|
              joined=join_regs(states[dest],regs)
              if states[dest]!=joined;states[dest]=joined;alias_states[dest]=[];queue<<dest unless queue.include?(dest);end
            end
            next
          end
        end
        if method
          receiver=op.start_with?('SSEND') ? self_value : safe ? regs.fetch(op=='GETIDX0' ? b : (op=='ARYCAT' ? a+1 : a)){unknown('missing-receiver-register')} : unknown('unsupported-entry')
          dynamic=GenericReachability::DYNAMIC_SENDS.include?(method)
          name_fact=dynamic ? regs.fetch(a+1){unknown('missing-dynamic-name')} : bottom
          overridden=dynamic && (types(receiver)&.any?{|f|lookup(dispatch_class(f),method)} || false)
          names=dynamic && !overridden && bounded?(receiver,method) && types(receiver).none?{|f|f['class']=='Class'} ? dynamic_names(name_fact) : nil
          keys=if dynamic && pending?(name_fact)
            []
          elsif names
            names.flat_map{|name|select_targets(receiver,name)}.uniq.sort
          else; select_targets(receiver,method)
          end
          ids=keys.map{|key|@methods.fetch(key)}
          args_count=overridden ? nil : argc(i,r)
          invocation_block=invocation_block_fact(i,regs,count:args_count,dynamic:dynamic,overridden:overridden)
          binding_receiver=dynamic && types(receiver)&.any?{|f|f['kind']=='class' || f['class']=='Class'} ? unknown('unmodeled-dynamic-class-binding') : forget_transient_names(receiver)
          call_entries={}
          keys.each do |key|
            id=@methods.fetch(key);callee=@records.fetch(id)
            selected_receiver=domain(binding_receiver).project{|values|AnalysisFact.known(values.select{|f|lookup(dispatch_class(f),key.split('#',2).last)==key})}
            if domain(selected_receiver).unknown?
              candidates=@snapshot['classes'].keys.select{|name|lookup(name,key.split('#',2).last)==key}.map{|name|{'class'=>name,'kind'=>'instance'}}
              candidates+=@snapshot['classes'].keys.map{|name|{'class'=>name,'kind'=>'class'}} if lookup('Class',key.split('#',2).last)==key
              selected_receiver=AnalysisFact.known(candidates).with_dependencies(domain(binding_receiver)) unless candidates.empty?
            end
            incoming= if safe && op!='BLKCALL' && argument_entry?(callee,args_count)
              {0=>selected_receiver}.merge(call_arguments(i,regs,args_count,shift: dynamic ? 1 : 0))
            else
              # Receiver binding is independent of argument/arity precision.
              (safe || op.start_with?('SSEND')) && op!='BLKCALL' ? {0=>selected_receiver} : {}
            end
            incoming[-1]=op=='BLKCALL' ? unknown('unmodeled-call-block') : invocation_block
            complete_optional_slots(callee,incoming,args_count) if safe && op!='BLKCALL' && argument_entry?(callee,args_count)
            incoming[-3]=integer_constant(args_count) if args_count
            call_entries[id]=join_regs(call_entries[id],incoming)
            calls[id]=join_regs(calls[id],incoming)
          end
          if method=='new'
            inits=bounded?(receiver,method) ? types(receiver).filter_map{|f|lookup(f['class'],'initialize') if f['kind']=='class'} : (@by_name['initialize']||[]).map(&:first)
            inits.uniq.each do |key|
              id=@methods.fetch(key);ids<<id
              incoming=bounded?(receiver,method) ? {0=>domain(receiver).project{|values|AnalysisFact.known(values.map{|f|{'class'=>f['class'],'kind'=>'instance'}})}} : {}
              incoming[-1]=invocation_block
              if !incoming.empty? && argument_entry?(@records.fetch(id),args_count)
                incoming.merge!(call_arguments(i,regs,args_count,shift: dynamic ? 1 : 0));complete_optional_slots(@records.fetch(id),incoming,args_count)
              end
              incoming[-3]=integer_constant(args_count) if args_count
              calls[id]=join_regs(calls[id],incoming)
            end
          end
          arguments=call_arguments(i,regs,args_count,shift: dynamic ? 1 : 0)
          native_block_edges=native_callback_invocations(receiver,method,arguments,count:args_count,block:invocation_block,
            instruction:i,record:r)
          method_edges=native_block_edges.nil? ? invocation_binding(receiver,method,arguments,count:args_count,block:invocation_block,instruction:i,record:r) : []
          method_edges.each do |target,incoming|
            calls[target]=join_regs(calls[target],incoming);ids<<target
          end
          blocks=!dynamic && block_targets(receiver,method)
          if blocks
            blocks.each do |id|
              incoming=bind_block_arguments(id,arguments,args_count)
              calls[id]=join_regs(calls[id],incoming);ids<<id
            end
          end
          direct_invocation_ids=(method_edges.map(&:first)+Array(blocks)).uniq
          direct_invocation_ids|=keys.filter_map do |key|
            id=@methods.fetch(key)
            id unless @snapshot.fetch('core_methods',{})[key]==id
          end
          callbacks=GenericReachability::NATIVE_CALLBACKS.fetch(method,[])
          callbacks=names ? names.flat_map{|name|GenericReachability::NATIVE_CALLBACKS.fetch(name,[])}.uniq : GenericReachability::NATIVE_CALLBACKS.values.flatten.uniq if dynamic
          # Recursive native calls inspect collection elements, not unrelated
          # scalar receivers. Unknown receivers keep the conservative closure.
          enum_dispatch=GenericReachability::ENUM_DISPATCH.include?(method) || (dynamic && (names.nil? || (names & GenericReachability::ENUM_DISPATCH).any?))
          enum_dispatch=false if method!='to_enum' && !dynamic && types(receiver) && types(receiver).all?{|f|f['class']!='Enumerator' || lookup(dispatch_class(f),method)}
          callbacks=callbacks-GenericReachability::ENUM_CALLBACKS if !enum_dispatch && GenericReachability::ENUM_DISPATCH.include?(method)
          callbacks=(callbacks+%w[keys values size call]).uniq if %w[each each_pair each_key each_value].include?(method) && (!types(receiver) || types(receiver).any?{|f|f['class']=='Hash'})
          if !enum_dispatch && bounded?(receiver,method) && types(receiver).none?{|f|collection_class?(f['class'])}
            callbacks=[] unless %w[new __to_int eql? hash respond_to? dup clone].include?(method) || (dynamic && types(receiver).any?{|f|f['class']=='Class' || f['kind']=='class'})
          end
          if method=='*' && types(arguments[1]) && types(arguments[1]).all?{|f|%w[Integer Float].include?(f['class'])}
            callbacks=[]
          end
          # The shared storage catalog includes Hash default/hash callbacks.
          # Array indexing can convert indices, but never invokes a Hash default.
          if !dynamic && %w[[] []=].include?(method) && bounded?(receiver,method) && types(receiver).all?{|f|f['class']=='Array' && !lookup(dispatch_class(f),method)}
            callbacks=callbacks & %w[to_int]
          end
          call_block=invocation_block
          enum_bindings=enum_dispatch && !dynamic ? enum_call_bindings(receiver,method,block_fact: call_block,returns: returns) : nil
          if enum_bindings
            callbacks=[]
            enum_bindings.each do |target,bound,incoming|
              select_targets(bound,target).each do |key|
                id=@methods.fetch(key);calls[id]=join_regs(calls[id],incoming);ids<<id
              end
            end
          end
          escape_block_arguments(call_block) if !dynamic && !blocks && keys.empty? && !enum_bindings && native_block_edges.nil? && %w[SENDB SSENDB].include?(op)
          escape_block_arguments(receiver) if !dynamic && method=='call' && !blocks
          arguments.each_value{|argument|escape_block_arguments(argument)} if dynamic || (keys.empty? && !blocks)
          # Native to_enum only constructs a descriptor; consumption supplies
          # the callback edge. Ruby overrides remain ordinary calls.
          callbacks=[] if method=='to_enum'
          callbacks=[] if pending?(receiver) || (dynamic && pending?(name_fact))
          # A proven native block invocation is a direct IREP edge. Preserve
          # its complete positional-entry metadata even when the native method
          # also has a Ruby method catalog entry.
          native_block_edges&.each do |target_id,incoming|
            calls[target_id]=join_regs(calls[target_id],incoming);ids<<target_id
          end
          if enum_dispatch || dynamic || keys.empty? || !bounded?(receiver,method) || %w[== eql? hash].include?(method)
            callbacks.each do |callback|
              next if native_block_edges && callback=='call'
              next if callback=='initialize'
              targets=enum_dispatch ? (callback=='call' && %w[to_a entries next next_values peek peek_values].include?(method) ? [lookup('Proc','call')].compact : (@by_name[callback]||[]).map(&:first)) : native_callback_target_classes(receiver,method,callback).filter_map{|name|lookup(name,callback)}.uniq
              if %w[join inspect to_s].include?(method) && %w[to_s inspect].include?(callback) && types(receiver)&.all?{|f|f['class']=='Array'}
                elements=array_elements(receiver)
                seen=[]
                loop do
                  nested=types(elements)&.select{|f|f['class']=='Array' && f['array_token'] && !seen.include?(f['array_token'])}
                  break if !nested || nested.empty?
                  seen |= nested.map{|f|f['array_token']}
                  elements=union(elements,array_elements(AnalysisFact.known(nested)))
                end
                targets=select_targets(elements,callback) if types(elements)
              end
              # External Host maps have String keys and nil default. Guest writes
              # invalidate this contract globally and trigger another round.
              if %w[[] fetch key? has_key?].include?(method) && !@host_hash_mutated && types(receiver)&.all?{|f|f['class']=='Hash' && f['host_string_keys']}
                targets=case callback
                when 'hash'
                  select_targets(arguments.fetch(1){unknown('missing-key')},'hash')
                when 'eql?'
                  select_targets(atom('String'),'eql?')
                when 'to_int'
                  select_targets(arguments.fetch(1){unknown('missing-key')},'hash').empty? ? [] : targets
                else; []
                end
              end
              targets=native_callback_targets(receiver,method,arguments,count:args_count,block:call_block,
                instruction:i,record:r,callback_role:callback,proposed:targets)
              targets.each do |key|
                incoming=native_callback_binding(receiver,method,arguments,count:args_count,block:call_block,
                  instruction:i,record:r,callback_role:callback,target:key)
                next unless incoming
                id=@methods.fetch(key);calls[id]=join_regs(calls[id],incoming);ids<<id
              end
            end
          end
          # Observe mutations after selecting callbacks: a fresh empty Hash
          # still hashes the key inserted by []=, then loses its empty proof.
          native_hash_observe_call(receiver,method,arguments,record:r,instruction:i)
          if keys.empty? && !method_edges.empty?
            result=method_edges.map{|target,_incoming|returns.fetch(target){AnalysisFact.pending("return:#{target}")}}.reduce(bottom){|left,right|union(left,right)}
          else
            result=keys.empty? ? native_result(receiver,method,i,regs) : keys.map{|key|sealed_core_return(key) || returns.fetch(@methods.fetch(key)){AnalysisFact.pending("return:#{@methods.fetch(key)}")}}.reduce(bottom){|l,v|union(l,v)}
          end
          if names
            shifted=regs.dup
            if args_count
              (1..args_count).each{|p|shifted[a+p]=regs.fetch(a+p+1){unknown('missing-call-argument')}}
            end
            result=names.map do |name|
              selected=select_targets(receiver,name)
              value=selected.map{|key|returns.fetch(@methods.fetch(key)){AnalysisFact.pending("return:#{@methods.fetch(key)}")}}.reduce(bottom){|left,right|union(left,right)}
              if selected.empty? || types(receiver).any?{|f|!lookup(dispatch_class(f),name)}
                value=union(value,native_result(receiver,name,i,shifted))
              end
              value
            end.reduce(bottom){|left,right|union(left,right)}
          elsif dynamic || (!bounded?(receiver,method) && !%w[__to_int __to_str].include?(method))
            result=unknown(dynamic ? 'dynamic-result-contract' : 'unbounded-call-result').with_dependencies(domain(receiver))
          end
          result=union(result,atom(method=='__to_int' ? 'Integer' : 'String')) if !dynamic && !bounded?(receiver,method) && %w[__to_int __to_str].include?(method)
          # A bounded union can include a native owner and a Ruby owner.
          if !dynamic && bounded?(receiver,method) && types(receiver).any?{|f|!lookup(dispatch_class(f),method)}
            result=union(result,native_result(receiver,method,i,regs)) unless keys.empty?
          end
          # A blockless Enumerator factory shares its method with consumers.
          # Analyze this site's proven inputs so their Proc return path cannot
          # contaminate the factory return. Keep all discovered call edges.
          if !@factory_return_probe && !dynamic && NativeValues::ENUM_METHODS.include?(method) && types(receiver)&.all?{|f|%w[Array String].include?(f['class'])} && domain(call_block).complete && types(call_block)&.all?{|f|f['class']=='NilClass'} && !keys.empty?
            @factory_return_probe=true
            begin
              result=call_entries.map do |id,incoming|
                probe=analyze(@records.fetch(id),incoming,returns,written)
                probe['calls'].each{|target,args|calls[target]=join_regs(calls[target],args);ids<<target}
                probe['captured_entries'].each{|target,args|calls[target]=join_regs(calls[target],args);ids<<target}
                probe['return']
              end.reduce(bottom){|x,y|union(x,y)}
            ensure
              @factory_return_probe=false
            end
          end
          result=blocks.map{|id|returns.fetch(id){AnalysisFact.pending("return:#{id}")}}.reduce(bottom){|x,y|union(x,y)} if blocks
          step_result=enum_step_result(receiver,method,returns,r,i) unless dynamic
          result=step_result if step_result
          if block_control_escape?(call_block) || (!dynamic && method=='call' && block_control_escape?(receiver))
            result=unknown('nonlocal-block-control');ret=union(ret,result)
          end
          arguments.each_value{|argument|widen_array_aliases(argument)} if !dynamic && method=='call' && !blocks && keys.empty?
          storage=array_storage_result(receiver,method,i,regs,r) unless dynamic
          result=storage if storage
          array_escape_effect(receiver,arguments,method,keys,!storage.nil?)
          widen_unknown_array_aliases(receiver) if dynamic
          widen_unknown_array_aliases(regs.fetch(a){unknown('unmodeled-array-concat-target')}) if op=='ARYCAT'
          arguments.each_value{|arg|widen_array_aliases(arg)} if op=='BLKCALL' && !types(receiver)&.all?{|f|f['class']=='Proc'}
          result=domain(receiver) if pending?(receiver)
          result=name_fact if dynamic && pending?(name_fact)
          if keys.empty? && domain(result).unknown? && arguments.values.any?{|value|pending?(value)}
            result=arguments.values.select{|value|pending?(value)}.reduce(bottom){|left,right|union(left,right)}
          end
          if !dynamic && method=='block_given?' && keys.empty?
            block=entry.fetch(-1){unknown('unmodeled-current-block')}
            result=domain(block).project{|values|AnalysisFact.known(values.map{|f|{'class'=>%w[NilClass FalseClass].include?(f['class']) ? 'FalseClass' : 'TrueClass','kind'=>'instance'}})}
          end
          result=domain(result).with_dependencies(domain(receiver),*arguments.values.map{|value|domain(value)},*(dynamic ? [name_fact] : []))
          sites[i['pc']]={'irep'=>r['id'],'pc'=>i['pc'],'method'=>method,'receiver'=>types(receiver)&.length==1 ? types(receiver).first : nil,'receiver_types'=>receiver,'argument_types'=>safe ? arguments : {},'native_callbacks'=>callbacks,'block_fact'=>call_block.manifest,'enum_bound_calls'=>enum_bindings&.map{|target,bound,_|{'method'=>target,'receiver_types'=>types(bound)}},'targets'=>keys,'dependencies'=>ids.uniq.sort,'dynamic_names'=>names,'native_dynamic_send'=>dynamic && bounded?(receiver,method) && !overridden,'name_fact'=>dynamic ? name_fact.manifest : nil,'input_fact'=>domain(receiver,dependency: "receiver:#{r['id']}:#{i['pc']}",cause: safe ? 'unknown-or-unmodeled-input' : 'unsupported-entry').manifest,'receiver_state'=>pending?(receiver) ? 'pending' : domain(receiver).unknown? ? 'unknown' : 'known','proof'=>pending?(receiver) ? 'pending: defer until dependencies resolve' : bounded?(receiver,method) ? 'CFG union and sealed method table' : 'unknown: all owners'}
          # A call can mutate any escaped String alias. Literal names are a
          # local proof only; no mutable literal crosses a call boundary.
          regs.transform_values!{|value|forget_transient_names(value)}
          if safe
            closure_write_slots(r).each{|slot|regs[slot]=unknown('captured-local-may-be-rebound') if regs.key?(slot)}
          else;regs={}
          end
          # Control outcomes are applied after all ordinary/native return
          # overrides. A terminal native transfer may suppress only this
          # site's normal CFG continuation; the default hook is a no-op.
          outcome=native_control_outcome(receiver,method,arguments,count:args_count,block:call_block,
            instruction:i,record:r,targets:keys,callback_targets:ids.uniq,block_targets:native_block_edges&.map(&:first)||[],direct_targets:direct_invocation_ids,normal_result:result)
          if outcome
            control_outcomes ||= {}
            control_outcomes[i['pc']]=outcome
            result=outcome.fetch(:normal,result)
          end
          control_targets ||= {}
          control_targets[i['pc']]=ids.uniq
          regs[a]=safe ? result : unknown('unsupported-entry')
        else
          case op
          when 'ENTER','NOP','DEBUG','JMP','JMPIF','JMPNOT','JMPNIL','JMPUW' then nil
          when 'SETIV'
            name=r['symbols'][b];value=safe ? regs.fetch(a){unknown('missing-write-register')} : unknown('unsupported-entry')
            native_hash_escape(value)
            # Mutable references must not export a stale snapshot identity.
            value=forget_transient_names(value).project{|values|AnalysisFact.known(values.map{|f|f.reject{|key,_|key=='object_id'}})}
            owner_fact=domain(safe ? self_value : unknown('unsupported-entry'),dependency: "self:#{r['id']}",cause: safe ? 'unknown-self' : 'unsupported-entry').project{|values|AnalysisFact.known(values.map{|f|ivar_owner(f)}.uniq)}
            owners=pending?(owner_fact) ? ['<pending-owner>'] : owner_fact.unknown? || owner_fact.values.empty? ? ['*'] : owner_fact.values
            by_owner=(write_types[name]||={})
            owners.each{|owner|by_owner[owner]=union(by_owner.fetch(owner){bottom},value.with_dependencies(owner_fact))}
          when 'MOVE';regs[a]=regs.fetch(b){unknown('missing-move-source')}
          when 'LOADSELF';regs[a]=self_value
          when 'GETIV'
            name=r['symbols'][b]
            ivar_input=domain(safe ? self_value : unknown('unsupported-entry'),dependency: "self:#{r['id']}",cause: safe ? 'unknown-self' : 'unsupported-entry')
            regs[a]=if pending?(ivar_input)
              ivar_input
            elsif !safe || ivar_input.unknown?
              unknown(safe ? 'unknown-ivar-self' : 'unsupported-entry').with_dependencies(ivar_input)
            elsif !written.is_a?(Hash) && written.include?(name)
              unknown('conservative-written-ivar')
            else
              ivar_input.project do |values|
                values.map do |f|
                  saved=read_instance_ivar_fact(f,name)
                  by_owner=written.is_a?(Hash) ? written.fetch(name,{}) : {}
                  relevant=[ivar_owner(f),'*'].uniq.select{|owner|by_owner.key?(owner)}
                  unless relevant.empty?
                    saved=saved.project{|items|AnalysisFact.known(items.map{|value|value.reject{|key,_|key=='object_id'}})}
                    relevant.each{|owner|saved=union(saved,by_owner[owner])}
                  end
                  saved
                end.reduce(bottom){|left,right|union(left,right)}
              end
            end
          when 'BLKPUSH';regs[a]=(b & 15)==0 ? entry.fetch(-1){unknown('unmodeled-current-block')} : (b & 15)==1 ? entry.fetch(-2){unknown('unmodeled-enclosing-block')} : unknown('unmodeled-enclosing-block')
          when 'GETUPVAR';regs[a]=captured_local_fact(entry,b,i['args'][2])
          when 'BLOCK','LAMBDA'
            child=r.fetch('children')[b]
            capture=captured_entry(r,n,regs,entry)
            native_hash_capture_escape(child,capture,record:r,instruction:i)
            @block_captures[child]=join_regs(@block_captures[child],capture)
            captured_entries[child]=join_regs(captured_entries[child],seed_block_arguments(child,capture))
            regs[a]=invocation_block_value(child,op,instruction:i)
          when 'GETCONST';name=r['symbols'][b];regs[a]=constant_fact(name)
          when 'STRING'
            text=[r['pool'][b].fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8)
            regs[a]=text.valid_encoding? ? AnalysisFact.known([{'class'=>'String','kind'=>'instance','literal'=>text,'transient_literal'=>true}]) : atom('String')
          when 'LOADSYM';regs[a]=AnalysisFact.known([{'class'=>'Symbol','kind'=>'instance','literal'=>r['symbols'][b]}])
          when 'ARRAY','ARRAY2'
            first=op=='ARRAY2' ? b : a;count=op=='ARRAY2' ? i['args'][2] : b
            content=(first...(first+count)).map{|slot|regs.fetch(slot){unknown('missing-array-element')}}.reduce(atom('NilClass')){|x,y|union(x,y)}
            fields=(first...(first+count)).map{|slot|regs.fetch(slot){unknown('missing-array-element')}}
            regs[a]=array_value("allocation:#{r['id']}:#{i['pc']}",content,fields: fields)
          when 'ARYPUSH'
            widen_unknown_array_aliases(regs.fetch(a){unknown('unmodeled-array-push-target')});regs={}
          when 'AREF'
            value=regs.fetch(b){unknown('missing-destructured-value')};index=i['args'][2]
            regs[a]=domain(value).project{|items|items.map{|f|f['class']=='Array' ? array_field(AnalysisFact.known([f]),index) : index==0 ? AnalysisFact.known([f]) : atom('NilClass')}.reduce(bottom){|x,y|union(x,y)}}
          when 'HASH';regs[a]=native_hash_allocation(r,i)
          when 'LOADNIL';regs[a]=atom('NilClass')
          when 'LOADTRUE';regs[a]=atom('TrueClass')
          when 'LOADFALSE';regs[a]=atom('FalseClass')
          when 'LOADL';regs[a]=r['pool'][b]&.key?('integer') ? atom('Integer') : r['pool'][b]&.key?('float_bits') ? atom('Float') : unknown('unsupported-pool-value')
          when 'LOADI_0','LOADI_1';regs[a]=AnalysisFact.known([{'class'=>'Integer','kind'=>'instance','integer_literal'=>op=='LOADI_0' ? 0 : 1}])
          when /\ALOADI/;regs[a]=atom('Integer')
          when 'RETURN','RETURN_BLK'
            value=op=='RETURN_BLK' && !@methods.value?(r['id']) ? unknown('nonlocal-block-return') : safe ? forget_transient_names(regs.fetch(a){unknown('missing-return-register')}) : unknown('unsupported-entry')
            ret=union(ret,value)
          when 'RETSELF';ret=union(ret,safe ? self_value : unknown('unsupported-entry'))
          when 'RETNIL';ret=union(ret,atom('NilClass'))
          when 'RETTRUE';ret=union(ret,atom('TrueClass'))
          when 'RETFALSE';ret=union(ret,atom('FalseClass'))
          else;regs={}
          end
        end
        if op=='MOVE' && a!=b
          related=[b]+aliases.flat_map{|x,y|x==b ? [y] : y==b ? [x] : []}
          aliases.reject!{|pair|pair.include?(a)}
          aliases=(aliases+related.map{|slot|[a,slot].sort}).uniq.sort
        elsif method || !%w[ENTER NOP DEBUG JMP JMPIF JMPNOT JMPNIL JMPUW SETIV RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP].include?(op)
          aliases.reject!{|pair|pair.include?(a)}
        end
        aliases=[] if regs.empty?
        # Sealed native raise has no normal successor. Catch handlers are
        # already conservatively seeded for records with exceptional control.
        if outcome && outcome[:stop_normal]
          terminal_paths[i['pc']]='control'
          next
        end
        if method=='raise' && keys.empty? && bounded?(receiver,method) && native_without_singleton_override?(method)
          terminal_paths[i['pc']]='raise'
          next
        end
        terminal_paths[i['pc']]='normal' if %w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(op)
        if successors(r,n).empty? && !%w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP].include?(op)
          terminal_paths[i['pc']]='unknown'
        elsif %w[RETURN_BLK BREAK STOP].include?(op)
          terminal_paths[i['pc']]='unknown'
        end
        literal_branch_successors(r,n,regs).each do |dest|
          edge_regs=branch_registers(r,n,dest,regs,aliases)
          next unless edge_regs
          joined=join_regs(states[dest],edge_regs)
          joined.select!{|slot,_|slot<0 || live_inputs[dest].include?(slot)}
          joined_aliases=alias_states.key?(dest) ? alias_states[dest] & aliases : aliases.dup
          next if states.key?(dest) && same_flow_state?(states[dest],joined) && alias_states[dest]==joined_aliases
          alias_states[dest]=joined_aliases;states[dest]=joined;queue<<dest unless queue.include?(dest);updates+=1
          raise 'receiver CFG limit' if updates>LIMIT*[r['nregs'],r['instructions'].length,1].max
        end
      end
      outcomes=control_outcomes||{}
      no_normal=preserve_bottom_normal_return? && terminal_paths.any? && terminal_paths.values.all?{|kind|kind=='control'} && ret.complete && ret.values==[] && outcomes.values.any?{|effect|effect[:stop_normal]} && outcomes.values.none?{|effect|effect[:pending] || effect[:unknown]}
      {'entry'=>entry,'captured_entries'=>captured_entries,'pc_facts'=>states.sort.to_h{|n,state|[r['instructions'][n]['pc'],state]},'calls'=>calls,'normal_return_fact'=>ret,'return'=>ret.complete && ret.values==[] && !no_normal ? unknown('no-return-summary') : ret,'control_outcomes'=>outcomes,'control_targets'=>control_targets||{},'terminal_paths'=>terminal_paths,'sites'=>sites.sort.map(&:last),'write_types'=>write_types,'writes'=>writes([r['id']]),'cfg_updates'=>updates,'safe'=>safe}
    end
    # Subclasses may refine captured-environment facts. The default remains
    # conservative for ancestor levels and preserves existing selection.
    def captured_local_fact(entry,slot,depth)
      depth==0 ? entry.fetch(-100-slot){unknown('unmodeled-captured-local')} : unknown('unmodeled-captured-ancestor')
    end
    def each_fact(value,&block)
      case value
      when AnalysisFact;block.call(value)
      when Hash;value.each_value{|item|each_fact(item,&block)}
      when Array;value.each{|item|each_fact(item,&block)}
      end
    end
    def resolve_tree(value)
      case value
      when AnalysisFact;value.resolved
      when Hash;value.transform_values{|item|resolve_tree(item)}
      when Array;value.map{|item|resolve_tree(item)}
      else;value
      end
    end
    # Close recursive seeded equations only after values, inputs and call edges
    # have stabilized. Pure waiting cycles have no seed and are refused.
    def close_completion(inputs,outputs)
      if @native_control_enabled && respond_to?(:compute_native_control_summary)
        unresolved=@native_control_enabled ? outputs.select{|_id,output|effect=output['control_effects'];effect && (effect['pending'] || effect['unknown'])} : {}
        raise 'native control effects remain pending or unmodeled at completion: '+unresolved.keys.sort.join(',') unless unresolved.empty?
      end
      dependencies=[];partial=0
      each_fact([inputs,outputs,@array_contents,@array_fields,@block_inputs,@block_captures]) do |value|
        next if value.complete
        partial+=1
        raise 'pending facts did not resolve at fixed point: retain complete baseline' if value.values==[]
        value.dependencies.each do |key|
          match=/\Areturn:(\d+)\z/.match(key)
          producer=match && outputs[match[1].to_i]&.fetch('return')
          control_match=/\Acontrol:(\d+)\z/.match(key)
          control=control_match && outputs[control_match[1].to_i]&.fetch('control_effects',nil)
          if control_match
            unless control && !control['pending'] && !control['unknown']
              raise 'pending control dependency did not resolve at fixed point: '+key
            end
            dependencies<<key
            next
          end
          unless producer && (producer.unknown? || !producer.values.empty?)
            raise 'pending dependency did not resolve at fixed point: '+key
          end
          dependencies<<key
        end
      end
      @array_contents=resolve_tree(@array_contents);@array_fields=resolve_tree(@array_fields)
      @block_inputs=resolve_tree(@block_inputs);@block_captures=resolve_tree(@block_captures)
      closed_inputs=resolve_tree(inputs);closed_returns=outputs.transform_values{|o|o['return'].resolved}
      @current_control_summaries=resolve_tree(outputs.transform_values{|o|o.fetch('control_effects',{'normal'=>o['normal_return_fact']||o['return'],'throws'=>[],'pending'=>false,'unknown'=>false})}) if respond_to?(:compute_native_control_summary)
      verified=closed_inputs.to_h{|id,entry|[id,analyze(@records.fetch(id),entry,closed_returns,@completion_written)]}
      outputs.each do |id,output|
        candidate=verified.fetch(id)
        unless tree(output['return'])==tree(candidate['return']) && tree(output['calls'])==tree(candidate['calls']) && tree(output['write_types'])==tree(candidate['write_types']) && tree(output['pc_facts'])==tree(candidate['pc_facts']) && tree(output['control_effects'])==tree(candidate['control_effects']) && output['sites'].map{|site|[site['pc'],site['targets'],site['dependencies']]}==candidate['sites'].map{|site|[site['pc'],site['targets'],site['dependencies']]}
          raise 'completion verification changed reachability or value facts'
        end
      end
      each_fact(verified){|value|raise 'pending facts remain after completion verification' unless value.complete}
      [verified,{'converged'=>true,'partial_facts_closed'=>partial,'dependencies'=>dependencies.uniq.sort,'verification'=>'reanalyze all reached methods with closed inputs and return summaries; values/calls/writes/targets unchanged'}]
    end
    def solve_types(roots,written)
      @completion_written=written
      inputs=roots.to_h{|id|[id,initial(id,roots)||{}]};returns={};history=[];previous_output_values=nil
      LIMIT.times do |round|
        heap_before=[@array_contents.dup,@array_fields.dup,@block_inputs.dup,@block_captures.dup,@callback_classes.dup,@host_hash_mutated]
        next_inputs=roots.to_h{|id|[id,initial(id,roots)||{}]};outputs={}
        inputs.sort.each do |id,entry|
          output=analyze(@records.fetch(id),entry,returns,written);outputs[id]=output
        end
        # Rebuild from roots, not from every previously reached body: otherwise
        # an obsolete recursive SCC would keep itself alive after its caller
        # becomes precise.
        reached={};queue=roots.dup
        until queue.empty?
          id=queue.shift;next if reached[id];reached[id]=true
          # A newly discovered parent's entry is not available this round.
          # Wait for its body before seeding children; missing data is not
          # proof that the enclosing self/block is arbitrary.
          next unless outputs[id]
          @records.fetch(id).fetch('children',[]).each do |child|
            parent_entry=inputs.fetch(id,{})
            block_entry=outputs[id]&.fetch('captured_entries',{})&.fetch(child,nil) || {0=>parent_entry.fetch(0){unknown('unmodeled-block-self')},-2=>parent_entry.fetch(-1){unknown('unmodeled-enclosing-block')}}
            next_inputs[child]=join_regs(next_inputs[child],block_entry);queue<<child
          end
          outputs[id]&.fetch('calls',{})&.each do |target,args|
            next_inputs[target]=join_regs(next_inputs[target],args);queue<<target
          end
        end
        outputs.select!{|id,_|reached[id]}
        next_returns=outputs.transform_values{|o|o['return']}
        # Completion flags can oscillate around a seeded recursive equation.
        # Close it once values and reachable call inputs stop changing; the
        # completion pass reexecutes every body and verifies calls/targets.
        output_values=tree(outputs.transform_values{|o|o.slice('entry','captured_entries','pc_facts','calls','return','write_types')})
        stable=previous_output_values==output_values && tree(inputs)==tree(next_inputs) && tree(returns)==tree(next_returns) && tree(heap_before)==tree([@array_contents,@array_fields,@block_inputs,@block_captures,@callback_classes,@host_hash_mutated])
        history<<{'round'=>round+1,'methods'=>outputs.length,'cfg_updates'=>outputs.values.sum{|o|o['cfg_updates']},'stable'=>stable}
        if stable
          unbound=outputs.values.flat_map{|o|o['captured_entries'].keys}.uniq.reject{|id|@block_inputs.key?(id)}
          unless unbound.empty?
            unbound.each{|id|bind_block_arguments(id,{},nil)}
            inputs=next_inputs;returns=next_returns;next
          end
          outputs,completion=close_completion(inputs,outputs)
          history.last['completion']=completion
          return [inputs.keys.sort,outputs,history]
        end
        previous_output_values=output_values
        inputs=next_inputs;returns=next_returns
      end
      raise 'receiver interprocedural limit'
    end
    def summarize_effects(outputs)
      effects=outputs.transform_values{|o|{'written_ivars'=>o['writes'],'native_or_opaque_calls'=>o['sites'].any?{|site|site['targets'].empty?} || !o['safe']}}
      rounds=0
      loop do
        rounds+=1;changed=false
        outputs.each do |id,output|
          dependencies=output['calls'].keys|@records.fetch(id).fetch('children',[])
          effect={'written_ivars'=>output['writes'].dup,'native_or_opaque_calls'=>effects[id]['native_or_opaque_calls']}
          dependencies.each do |target|
            callee=effects[target]
            if callee
              effect['written_ivars']|=callee['written_ivars'];effect['native_or_opaque_calls']||=callee['native_or_opaque_calls']
            else
              effect['native_or_opaque_calls']=true
            end
          end
          effect['written_ivars'].sort!
          if effects[id]!=effect;effects[id]=effect;changed=true;end
        end
        break unless changed
      end
      outputs.each{|id,output|output['effects']=effects.fetch(id)}
      {'converged'=>true,'rounds'=>rounds}
    end
    def refine(roots)
      # Dynamic sends and dead initializers form a circular dependency. Start
      # with snapshot facts, then add reached writers and solve again. This
      # mode may widen within the complete baseline; only a fixed point is used.
      current=@baseline;written=@has_dynamic ? {} : writes(current);history=[]
      LIMIT.times do |round|
        ids,outputs,type_history=solve_types(roots,written)
        raise 'receiver reachability escaped baseline' unless (ids-(@has_dynamic ? @baseline : current)).empty?
        next_written=if @has_dynamic
          outputs.values.each_with_object({}) do |o,acc|
            o['write_types'].each do |name,owners|
              combined=(acc[name]||={})
              owners.each{|owner,value|combined[owner]=union(combined.fetch(owner){bottom},value)}
            end
          end
        else; writes(ids)
        end
        raise 'pending write facts did not resolve: retain complete baseline' if next_written.is_a?(Hash) && next_written.values.any?{|owners|owners.key?('<pending-owner>') || owners.values.any?{|value|domain(value).pending?}}
        stable=current.sort==ids && written==next_written
        history<<{'round'=>round+1,'retained_ireps'=>ids,'written_ivars'=>next_written.is_a?(Hash) ? next_written.keys.sort : next_written,'write_owner_class_summaries'=>next_written.is_a?(Hash) ? next_written : nil,'type_rounds'=>type_history,'stable'=>stable}
        if stable
          effect_fixpoint=summarize_effects(outputs)
          @manifest={'enabled'=>true,'fact_flow'=>{'version'=>2,'scope'=>'receiver analysis','legacy_conversion'=>'manifest only','methods'=>tree(outputs,flow: true)},'dynamic_send_receiver_selection'=>@has_dynamic,'write_refinement'=>@has_dynamic ? 'recompute and allow widening within baseline' : 'descending reachability','exact_entry_self'=>@exact_entry,'native_callback_classes'=>@callback_classes.sort,'written_ivars'=>written.is_a?(Hash) ? written.keys.sort : written,'write_owner_class_summaries'=>written.is_a?(Hash) ? written : nil,'sites'=>outputs.values.flat_map{|o|o['sites']},'method_summaries'=>outputs,'array_content_summaries'=>@array_contents,'array_field_summaries'=>@array_fields,'effect_fixed_point'=>effect_fixpoint,'fixed_point'=>{'converged'=>true,'rounds'=>history.length,'history'=>history},'rule'=>'CFG union; interprocedural arguments/returns; native callbacks bounded by saved/input/referenced classes; unknown/catch/optional/closure boundaries widen; dead writes removed only after reachability proof; no WAT feedback'}
          @manifest=tree(@manifest)
          return @baseline.select{|id|ids.include?(id)}
        end
        current=ids;written=next_written
      end
      raise 'receiver reachability limit'
    rescue RuntimeError=>error
      @manifest={'enabled'=>true,'fallback'=>error.message,'fixed_point'=>{'converged'=>false},'rule'=>'analysis refused: entire baseline retained'}
      @baseline
    end
  end
end
