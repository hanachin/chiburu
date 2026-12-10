# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  class WatGenerator
    alias_method :array_runtime_before_dynamic_fill, :app_array_runtime_wat
    def app_array_runtime_wat
      wat=array_runtime_before_dynamic_fill
      return wat unless @array_constructor_sites && @array_constructor_sites.any?{|site|site['lowering']=='dynamic-fill'}
      wat + ModuleIR::NativeCollectionRuntimeIR.write_function(ModuleIR::NativeCollectionRuntimeIR.array_dynamic_fill)












    end
    alias_method :creation_types_before_dynamic_fill, :app_collection_created_types!
    def app_collection_created_types!(record,ins,before,state)
      data=ins['array_dynamic_fill'];return creation_types_before_dynamic_fill(record,ins,before,state) unless data
      count=before[data['count_register']]&.first
      raise Unsupported,'Array.new runtime size must be Integer on every path' unless count && count.atoms==[:integer]
      value=before[data['fill_register']]&.first
      raise Unsupported,'Array.new fill type is uncomputed' unless value && !value.atoms.empty? && !value.atoms.include?(:unknown)
      oid=ins.fetch('app_collection_site')['site_id']
      @app_collection_fact_keys.each do |(kind,id,selector),key|
        next unless kind=='Array.slot' && id==oid
        type=selector=='*' ? value : value.union(TypeSet.new([:nil]))
        type=state[key].first.union(type) if app_allocation_many?(oid) && state[key]
        state[key]=[type,"dynamic-fill:#{ins['pc']}"]
      end
    end
    alias_method :creation_heap_before_dynamic_fill, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      data=ins['array_dynamic_fill'];return creation_heap_before_dynamic_fill(record,ins,operation,state,symbolic,capture_before) unless data
      values=capture_before.fetch(:capture_values);fill=values.fetch(data['fill_register']);count=values.fetch(data['count_register']);oid=ins.fetch('app_collection_site')['site_id']
      lengths=count.literals.select{|n|n.is_a?(Integer) && n>=0 && n<=131000}
      lengths=[] if lengths.length!=count.literals.length
      fact=HeapFact.new(type:fill.types.to_s,literals:fill.literals,points_to:fill.points_to,versions:["dynamic-fill:#{ins['pc']}"])
      @app_collection_fact_keys.each_key do |kind,id,selector|
        next unless kind=='Array.slot' && id==oid
        element=fact
        if selector.is_a?(Integer)
          element=fact.join(heap_fact_for_snapshot_value(nil))
        end
        element=state[[kind,id,selector]].join(element) if app_allocation_many?(oid) && state[[kind,id,selector]] && !state[[kind,id,selector]].type.empty?
        state[[kind,id,selector]]=element;symbolic[[kind,id,selector]]=[{'source_pc'=>ins['pc'],'fact'=>element}]
      end
      key=['Array.length',oid,'length']
      lengths=[] if app_allocation_many?(oid)
      state[key]=HeapFact.new(type:'integer',literals:lengths,points_to:[],versions:["dynamic-fill:#{ins['pc']}"])
      symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
      operation['array_dynamic_fill']=data.merge('proof'=>'current Integer size and fill CellFact')
    end
    alias_method :rescue_class_before_dynamic_fill, :sealed_rescue_class?
    def sealed_rescue_class?(name)
      ((@snapshot['native_missing_error_profile'] || (@array_constructor_sites && !@array_constructor_sites.empty?)) && %w[ArgumentError FrozenError NoMethodError NameError StandardError Exception].include?(name)) || rescue_class_before_dynamic_fill(name)
    end
    def array_native_error_kind(ins)
      {'RangeError'=>:range_error,'FrozenError'=>:frozen_error,'NoMethodError'=>:no_method_error}.fetch(ins['array_error_class'],:argument_error)
    end
    def array_native_error_origin(ins)
      {'RangeError'=>'guest-codec-range-error-v1','FrozenError'=>'guest-array-frozen-error-v1','NoMethodError'=>'guest-array-method-error-v1'}.fetch(ins['array_error_class'],'guest-array-size-error-v1')
    end
    alias_method :before_size_error_type, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      return before_size_error_type(record,ins,facts,domain,phase,last:last) unless ins['array_size_error']
      facts[ins['args'][0]]=[TypeSet.new([array_native_error_kind(ins)]),"array-size-error:#{ins['pc']}"]
      true
    end
    alias_method :before_size_error_transfer, :transfer_value_types
    def transfer_value_types(record,last,input,facts,selector,**options)
      return TypeSet.new([array_native_error_kind(last)]) if last['array_size_error'] && selector=='RAISE'
      before_size_error_transfer(record,last,input,facts,selector,**options)
    end
    alias_method :before_size_error_payload, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      if ins['array_size_error']
        klass=ins['array_error_class'] || 'ArgumentError';kind=array_native_error_kind(ins).to_s;origin=array_native_error_origin(ins)
        return [{kind:'RAISE',target:nil,payload:{'provenances'=>[origin],'value_type'=>kind,'return_type'=>kind,'effects'=>{'allocs'=>[klass,'String'],'raises'=>[klass],'control_exits'=>['RAISE']}}}]
      end
      before_size_error_payload(record,ins,phase:phase)
    end
    alias_method :before_size_error_provenance, :guest_exception_provenance_classes
    def guest_exception_provenance_classes
      before_size_error_provenance.merge('guest-codec-range-error-v1'=>'RangeError','guest-array-size-error-v1'=>'ArgumentError','guest-array-frozen-error-v1'=>'FrozenError','guest-array-method-error-v1'=>'NoMethodError')
    end
    alias_method :before_size_error_event, :capture_event_value
    def capture_event_value(record,last,domain,selector,payloads)
      if last['array_size_error'] && selector=='RAISE'
        expression={'exception'=>last['array_error_class'] || 'ArgumentError'}
        if (details=last['missing_error_details']) && details['arguments_register']
          %w[arguments receiver].each do |field|
            value=domain[:capture_values][details[field+'_register']]
            raise Unsupported,"native missing #{field} has no captured value" unless value
            expression['missing_'+field]=value.to_h.merge(types:value.types.to_s)
          end
        end
        return CellFact.new(types:TypeSet.new([array_native_error_kind(last)]),expressions:[expression])
      end
      before_size_error_event(record,last,domain,selector,payloads)
    end
    alias_method :before_array_size_error_wat, :splat_error_wat
    def splat_error_wat(record,ins)
      return before_array_size_error_wat(record,ins) unless (message=ins['array_size_error'])
      address=literal(message.unpack1('H*'));klass=@snapshot['classes'].fetch(ins['array_error_class'] || 'ArgumentError')['id'];origin=array_native_error_origin(ins)
      details=ins['missing_error_details'];fields=details && details['arguments_register'];bytes=fields ? 64 : details ? 48 : 40;payload_bytes=fields ? 32 : details ? 16 : 8
      name_store=details ? "(i64.store offset=40 (i32.wrap_i64 (local.get $tmp)) (i64.const #{graph_symbol_id(details['selector'])*8+3}))\n" : ''
      name_store+="(i64.store offset=48 (i32.wrap_i64 (local.get $tmp)) #{get(details['arguments_register'])})\n(i64.store offset=56 (i32.wrap_i64 (local.get $tmp)) #{get(details['receiver_register'])})\n" if fields
      "(local.set $tmp (i64.extend_i32_u (call $alloc (i32.const #{bytes})))) (call $init_header (i32.wrap_i64 (local.get $tmp)) (i32.const 7) (i32.const #{payload_bytes}))\n(i32.store offset=8 (i32.wrap_i64 (local.get $tmp)) (i32.const #{klass}))\n(i64.store offset=32 (i32.wrap_i64 (local.get $tmp)) (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})))\n#{name_store}(local.set $value (local.get $tmp)) (local.set $status (i32.const 1)) (local.set $target (i64.const 0))\n#{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>[origin]})}\n#{emit_nonzero_result_exit(record)}"
    end
    alias_method :before_dynamic_size_memory_generate, :generate
    def generate
      wat=before_dynamic_size_memory_generate
      if @array_constructor_sites && @array_constructor_sites.any?{|site|%w[dynamic-fill block-loop initialize-loop initialize-copy].include?(site['lowering'])}
        wat=wat.sub(/(\(memory \(export "memory"\) \d+) 16\)/,'\\1 64)')
        wat=wat.gsub('(i32.const 1048568)','(i32.const 4194296)').gsub('(i32.const 1048576)','(i32.const 4194304)')
        @manifest['array_dynamic_size_memory']={'maximum_bytes'=>4194304,'growth'=>'on allocation','initial_pages'=>'unchanged'}
      end
      wat
    end
    alias_method :message_before_array_size_error, :sealed_exception_message_site?
    def sealed_exception_message_site?(record,ins,kind)
      atoms=kind.is_a?(TypeSet) ? kind.atoms : [kind]
      if (@snapshot['native_missing_error_profile'] || (@array_constructor_sites && !@array_constructor_sites.empty?)) && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='message' && (ins['op']=='SEND0' || ins['args'][2]==0)
        return true if !atoms.empty? && (atoms-[:argument_error,:frozen_error,:no_method_error]).empty?
      end
      message_before_array_size_error(record,ins,kind)
    end
    def dynamically_filled_array?(oid)
      object=@object_by_id[oid];site=object && @app_collection_allocation_sites[object['allocation_site']]
      site && instructions(@snapshot['ireps'].fetch(site['source_irep'])).any?{|i|i['pc']==site['pc'] && i['array_dynamic_fill']}
    end
    alias_method :write_types_before_dynamic_push, :app_collection_type_write!
    def app_collection_type_write!(ins,state)
      write_types_before_dynamic_push(ins,state)
      return unless ins['op']=='APPPUSH'
      data=ins['collection_operation']
      (data['location_object_ids'] || data['object_ids']).each do |oid|
        next unless dynamically_filled_array?(oid)
        summary=state[@app_collection_fact_keys[['Array.slot',oid,'*']]]&.first
        next unless summary
        @app_collection_fact_keys.each do |(kind,id,selector),key|
          next unless kind=='Array.slot' && id==oid && selector.is_a?(Integer)
          old=state[key]&.first || TypeSet.new([])
          state[key]=[old.union(summary),"dynamic-push:#{ins['pc']}"]
        end
      end
    end
    alias_method :pushed_before_dynamic_push, :app_collection_pushed!
    def app_collection_pushed!(ins,incoming,state,symbolic)
      pushed_before_dynamic_push(ins,incoming,state,symbolic)
      return unless ins['op']=='APPPUSH'
      ins['collection_operation']['object_ids'].each do |oid|
        next unless dynamically_filled_array?(oid)
        summary=state[['Array.slot',oid,'*']];next unless summary
        @app_collection_fact_keys.each_key do |kind,id,selector|
          next unless kind=='Array.slot' && id==oid && selector.is_a?(Integer)
          key=[kind,id,selector];old=state[key]
          state[key]=old ? old.join(summary) : summary
          symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
        end
      end
    end
    alias_method :prepare_facts_before_dynamic_fill, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      prepare_facts_before_dynamic_fill
      key=@app_collection_fact_keys.values.min.to_i-1
      @app_collection_allocation_sites.each_value do |site|
        oid=site['site_id'];next unless dynamically_filled_array?(oid)
        location=['Array.slot',oid,'*']
        unless @app_collection_fact_keys.key?(location)
          @app_collection_fact_keys[location]=key;key-=1
        end
      end
    end
  end
end
