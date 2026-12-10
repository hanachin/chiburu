# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    ARITHMETIC_METHODS={'ADD'=>'+','SUB'=>'-','MUL'=>'*','DIV'=>'/','EQ'=>'==','LT'=>'<','LE'=>'<=','GT'=>'>','GE'=>'>='}.freeze
    NEW_ARITHMETIC_OPS=%w[MUL DIV LE GT GE].freeze

    alias_method :prepare_instances_before_arithmetic, :prepare_instance_receivers!
    def prepare_instance_receivers!
      needed=@ireps.any? do |record|
        instructions(record).any? do |ins|
          NEW_ARITHMETIC_OPS.include?(ins['op']) ||
            (%w[SEND SEND0].include?(ins['op']) && %w[* / <= > >=].include?(symbol(record,ins['args'][1])))
        end
      end
      if needed && @snapshot['schema_version']==4
        @arithmetic_profile=true
        prepare_singleton_catalog!
        @app_allocation_requested=true;@app_collection_requested=true
        @app_returned_reference_requested=true
        prepare_app_instance_contexts!
      else
        prepare_instances_before_arithmetic
      end
    end

    def app_lower_arithmetic_receivers!(record,receiver)
      instructions(record).each do |ins|
        source=ins['arithmetic_source_opcode'] || ins['op']
        name=ins['arithmetic_method'] || ARITHMETIC_METHODS[source]
        if !name && ins['op']=='SEND' && ins['args'][2]==1
          candidate=symbol(record,ins['args'][1])
          name=candidate if ARITHMETIC_METHODS.values.include?(candidate)
        end
        next unless name
        origins=app_reaching_reference_definitions(record,ins['args'][0],ins['pc'])
        targets=origins.compact.flat_map{|origin|app_receiver_candidates(record,origin['args'][0],origin['pc']+1,receiver)}
        targets=app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver) if targets.empty?
        targets=(targets+Array(ins['arithmetic_receiver_ids']).map{|oid|@object_by_id.fetch(oid)}).uniq{|object|object['id']}
        next if targets.empty? || targets.none?{|object|object['kind']=='Instance'}
        raise Unsupported,'arithmetic receiver candidate is not an Instance' unless targets.all?{|object|object['kind']=='Instance'}
        # Existing call binding will require the current receiver's type and
        # points_to proof; a mixed scalar/Instance value cannot use this path.
        sym=record['symbols'].index(name) || record['symbols'].length.tap{record['symbols']<<name}
        ins['op']='SEND';ins['args']=[ins['args'][0],sym,1];ins['arithmetic_source_opcode']=source;ins['arithmetic_method']=name;ins['arithmetic_receiver_ids']=targets.map{|object|object['id']}
        compiled=@ireps.fetch(record['id']);compiled['symbols']=record['symbols'].dup
        destination=instructions(compiled).find{|entry|entry['pc']==ins['pc']}
        destination.replace(Marshal.load(Marshal.dump(ins))) if destination
      end
      @app_reference_reaching_cache={}
    end

    alias_method :capture_before_arithmetic_receiver, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if ins['arithmetic_source_opcode'] && capture_enabled?
        value=domain[:capture_values][ins['args'][0]]
        unless value && value.types.atoms==[:instance] && !value.points_to.empty?
          raise Unsupported,'arithmetic method fallback requires current Instance-only receiver proof'
        end
      end
      capture_before_arithmetic_receiver(record,ins,facts,domain,phase,last:last)
    end

    def arithmetic_divisor_nonzero?(record,ins)
      values=common_literal_indices(record,ins['args'][0]+1,ins['pc'])
      values && !values.empty? && values.none?(&:zero?)
    end

    def arithmetic_division_site?(record,ins)
      return false unless ins && !ins['app_receiver_binding']
      (ins['op']=='DIV' || (%w[SEND SSEND].include?(ins['op']) && symbol(record,ins['args'][1])=='/' && ins['args'][2]==1)) && !arithmetic_divisor_nonzero?(record,ins)
    end

    alias_method :raise_transfer_before_arithmetic, :raise_transfer_site?
    def raise_transfer_site?(record,ins)
      arithmetic_division_site?(record,ins) || raise_transfer_before_arithmetic(record,ins)
    end

    alias_method :payload_variants_before_arithmetic, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      if arithmetic_division_site?(record,ins)
        return [{kind:'NORMAL',target:nil,payload:{'effects'=>{}}},
          {kind:'RAISE',target:nil,payload:{'provenances'=>['guest-zero-division-error-v1'],
            'value_type'=>'zero_division_error','return_type'=>'zero_division_error','effects'=>{'allocs'=>['ZeroDivisionError','String'],
            'raises'=>['ZeroDivisionError'],'control_exits'=>['RAISE']}}}]
      end
      payload_variants_before_arithmetic(record,ins,phase:phase)
    end

    alias_method :capture_value_before_arithmetic, :capture_event_value
    def capture_event_value(record,last,domain,selector,payloads)
      if selector=='RAISE' && arithmetic_division_site?(record,last)
        return CellFact.new(types:TypeSet.new([:zero_division_error]),expressions:[{'exception'=>'ZeroDivisionError'}])
      end
      capture_value_before_arithmetic(record,last,domain,selector,payloads)
    end

    alias_method :exception_classes_before_arithmetic, :guest_exception_provenance_classes
    def guest_exception_provenance_classes
      result=exception_classes_before_arithmetic
      @snapshot.fetch('classes').key?('ZeroDivisionError') ? result.merge('guest-zero-division-error-v1'=>'ZeroDivisionError') : result
    end

    alias_method :rescue_class_before_arithmetic, :sealed_rescue_class?
    def sealed_rescue_class?(name)
      return true if @snapshot.fetch('classes').key?('ZeroDivisionError') && %w[ZeroDivisionError StandardError Exception].include?(name)
      rescue_class_before_arithmetic(name)
    end

    alias_method :exception_matches_before_arithmetic, :sealed_exception_matches?
    def sealed_exception_matches?(name,expected)
      return exception_matches_before_arithmetic(name,expected) unless @snapshot.fetch('classes').key?('ZeroDivisionError')
      visited=Set.new
      while name
        return true if name==expected
        raise Unsupported,'cyclic arithmetic exception ancestry' unless visited.add?(name)
        metadata=@snapshot.fetch('classes').fetch(name)
        raise Unsupported,'unsealed arithmetic exception class' if metadata['reopened'] || !metadata['builtin']
        name=@snapshot['classes'].find{|_,klass|klass['id']==metadata['super']}&.first
      end
      false
    end

    alias_method :message_site_before_arithmetic, :sealed_exception_message_site?
    def sealed_exception_message_site?(record,ins,kind)
      atoms=kind.is_a?(TypeSet) ? kind.atoms : [kind]
      if @snapshot.fetch('classes').key?('ZeroDivisionError') && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='message' && (ins['op']=='SEND0' || ins['args'][2]==0)
        return true if !atoms.empty? && (atoms-[:zero_division_error,:runtime_error,:argument_error,:local_jump_error]).empty?
      end
      message_site_before_arithmetic(record,ins,kind)
    end

    alias_method :general_control_before_arithmetic, :general_control?
    def general_control?(record)
      # Use the existing structured outcome model for numeric exception types.
      return true if !record.fetch('catch_handlers',[]).empty? && @snapshot.fetch('classes').key?('ZeroDivisionError')
      general_control_before_arithmetic(record)
    end

    def arithmetic_division_wat(record,ins,left,right)
      return set(ins['args'][0],"(call $int_div #{left} #{right})") if arithmetic_divisor_nonzero?(record,ins)
      message='divided by 0';address=literal(message.unpack1('H*'))
      error="(local.set $value (call $new_zero_division_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})))) (local.set $status (i32.const 1)) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-zero-division-error-v1']})} #{emit_nonzero_result_exit(record)}"
      "(if (i64.eq #{right} (i64.const 1)) (then #{error}))\n#{set(ins['args'][0],"(call $int_div #{left} #{right})")}"
    end

    alias_method :value_runtime_before_arithmetic, :value_runtime_wat
    def value_runtime_wat
      value_runtime_before_arithmetic+arithmetic_runtime_wat
    end

    def arithmetic_runtime_wat; require_relative 'string_numeric_native_ir'
      StringNumericNativeIR.arithmetic_runtime_fields(
        zero_division_error: @snapshot.dig('classes','ZeroDivisionError','id') || 0)
    end
  end
end
