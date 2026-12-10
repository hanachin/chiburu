# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_missing_key_site?(record,ins)
      data=ins && ins['hash_api'];data && (data['name']=='fetch_values' || (data['name']=='fetch' && data['argc']==1))
    end
    alias_method :transfer_before_hash_errors, :raise_transfer_site?
    def raise_transfer_site?(record,ins)
      hash_missing_key_site?(record,ins) || transfer_before_hash_errors(record,ins)
    end
    alias_method :variants_before_hash_errors, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      if hash_missing_key_site?(record,ins)
        return [{kind:'NORMAL',target:nil,payload:{'effects'=>{}}},
          {kind:'RAISE',target:nil,payload:{'provenances'=>['guest-key-error-v1'],'value_type'=>'key_error','return_type'=>'key_error',
          'effects'=>{'allocs'=>['KeyError','String'],'raises'=>['KeyError'],'control_exits'=>['RAISE']}}}]
      end
      variants_before_hash_errors(record,ins,phase:phase)
    end
    alias_method :event_before_hash_errors, :capture_event_value
    def capture_event_value(record,last,domain,selector,payloads)
      return CellFact.new(types:TypeSet.new([:key_error]),expressions:[{'exception'=>'KeyError'}]) if selector=='RAISE' && hash_missing_key_site?(record,last)
      event_before_hash_errors(record,last,domain,selector,payloads)
    end
    alias_method :provenance_before_hash_errors, :guest_exception_provenance_classes
    def guest_exception_provenance_classes
      map=provenance_before_hash_errors
      @snapshot['classes'].key?('KeyError') ? map.merge('guest-key-error-v1'=>'KeyError') : map
    end
    alias_method :sealed_class_before_hash_errors, :sealed_rescue_class?
    def sealed_rescue_class?(name)
      return true if @snapshot['classes'].key?('KeyError') && %w[KeyError StandardError Exception].include?(name)
      sealed_class_before_hash_errors(name)
    end
    alias_method :matches_before_hash_errors, :sealed_exception_matches?
    def sealed_exception_matches?(name,expected)
      return matches_before_hash_errors(name,expected) unless name=='KeyError'
      visited=Set.new
      while name
        return true if name==expected
        raise Unsupported,'cyclic Hash exception ancestry' unless visited.add?(name)
        meta=@snapshot['classes'].fetch(name);raise Unsupported,'unsealed Hash exception' if meta['reopened'] || !meta['builtin']
        name=@snapshot['classes'].find{|_,c|c['id']==meta['super']}&.first
      end
      false
    end
    alias_method :message_before_hash_errors, :sealed_exception_message_site?
    def sealed_exception_message_site?(record,ins,kind)
      atoms=kind.is_a?(TypeSet) ? kind.atoms : [kind]
      if @snapshot['classes'].key?('KeyError') && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='message' && (ins['op']=='SEND0' || ins['args'][2]==0)
        return true if !atoms.empty? && (atoms-[:key_error,:zero_division_error,:runtime_error,:argument_error,:local_jump_error]).empty?
      end
      message_before_hash_errors(record,ins,kind)
    end
    alias_method :general_before_hash_errors, :general_control?
    def general_control?(record)
      return true if !record.fetch('catch_handlers',[]).empty? && @snapshot['classes'].key?('KeyError')
      general_before_hash_errors(record)
    end
    def hash_key_inspect(record,register,pc)
      definition=app_reference_definition(record,register,pc);key=definition && graph_key_definition(record,definition)
      raise Unsupported,'Hash missing-key exception currently requires literal key inspection' unless key
      return [key['bytes']].pack('H*').inspect if key.key?('bytes')
      value=key.key?('scalar') ? key['scalar'] : key
      return ":#{value['symbol']}" if value.is_a?(Hash) && value.key?('symbol')
      raise Unsupported,'Hash key inspection requires scalar literal' unless value.nil? || value==true || value==false || value.is_a?(Integer)
      value.inspect
    end
    alias_method :wat_before_hash_errors, :hash_api_wat
    def hash_api_wat(record,ins)
      return wat_before_hash_errors(record,ins) unless hash_missing_key_site?(record,ins)
      a=ins['args'][0];guards=(1..ins['hash_api']['argc']).map do |index|
        message='Key not found: '+hash_key_inspect(record,a+index,ins['pc']);address=literal(message.unpack1('H*'))
        error="(local.set $value (call $new_hash_key_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})))) (local.set $status (i32.const 1)) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-key-error-v1']})} #{emit_nonzero_result_exit(record)}"
        "(if (i64.eq (call $app_hash_has_key #{get(a)} #{get(a+index)}) (i64.const 2)) (then #{error}))"
      end
      (guards+[wat_before_hash_errors(record,ins)]).join("\n")
    end
    alias_method :runtime_before_hash_errors, :app_hash_runtime_wat
    def app_hash_runtime_wat
      runtime_before_hash_errors+<<~WAT
      (func $new_hash_key_error (param $message i64) (result i64) (local $p i32)
        (local.set $p (call $alloc (i32.const 40))) (call $init_header (local.get $p) (i32.const 7) (i32.const 8))
        (i32.store offset=8 (local.get $p) (i32.const #{@snapshot.dig('classes','KeyError','id') || 0}))
        (i64.store offset=32 (local.get $p) (local.get $message)) (i64.extend_i32_u (local.get $p)))
      WAT
    end
  end
end
