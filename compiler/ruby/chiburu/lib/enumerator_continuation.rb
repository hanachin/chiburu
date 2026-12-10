# frozen_string_literal: true
module ChiburuPrototype
  # Suspend the existing frame chain. A yield must not unwind rescue/ensure.
  module EnumeratorContinuation
    STEPS=%w[next next_values peek peek_values].freeze
    def initialize(snapshot, **options)
      application_ids=snapshot['ireps'].map{|r|r['id']}
      super
      sites=@reachability_manifest.dig('receiver_facts','sites')
      consumes=@active_ireps.any?{|r|r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && STEPS.include?(r['symbols'][i['args'][1]])}}
      consumes ||= sites.nil? && @active_ireps.any?{|r|r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && GenericReachability::DYNAMIC_SENDS.include?(r['symbols'][i['args'][1]])}}
      if sites
        consumes=sites.any? do |site|
          receiver=site['receiver_types']
          possible=receiver.nil? || receiver.any?{|f|f['class']=='Enumerator'}
          possible && (STEPS.include?(site['method']) || (site['native_dynamic_send'] && (site['dynamic_names'].nil? || (site['dynamic_names'] & STEPS).any?)))
        end
      end
      originals=@snapshot.fetch('native_enum_step_definitions',{})
      targets=sites && sites.select{|site|STEPS.include?(site['method'])}.flat_map do |site|
        names=(site['receiver_types'] || []).flat_map{|f|f['enum_methods'] || []}
        (site['enum_bound_calls'] || []).select{|target|names.include?(target['method'])}
      end
      custom=if targets && !targets.empty?
        targets.any? do |target|
          (target['receiver_types'] || []).any? do |receiver|
            klass=receiver['class'];seen=[];id=nil;key=nil
            while klass && !seen.include?(klass)
              seen<<klass;key="#{klass}##{target['method']}";id=@active_methods[key];break if id
              parent=@snapshot['classes'].dig(klass,'super');klass=@snapshot['classes'].find{|_,v|v['id']==parent}&.first
            end
            id && originals[key]!=id && target['method']!='__array_enum_step'
          end
        end
      else
        @active_methods.any?{|key,id|NativeValues::ENUM_METHODS.include?(key.split('#',2).last) && originals[key]!=id}
      end
      @enum_continuation=!!(consumes && custom)
      descriptors=(sites || []).flat_map{|site|site['receiver_types'] || []}.select{|f|f['class']=='Enumerator'}
      @enum_custom_descriptors=@enum_continuation || descriptors.any? do |f|
        ((f['enum_methods'] || [])-NativeValues::ENUM_METHODS).any? || (f['enum_receiver'] || []).any?{|r|!%w[Array Hash String].include?(r['class'])}
      end
      @enum_custom_descriptors ||= @snapshot['objects'].any?{|o|o['kind']=='Enumerator' && !NativeValues::ENUM_METHODS.include?(o['method'])}
      @enum_custom_descriptors ||= sites.nil? && @active_ireps.any?{|r|application_ids.include?(r['id']) && r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && r['symbols'][i['args'][1]]=='to_enum'}}
      @manifest['enumerator_continuation']={'enabled'=>@enum_continuation,'protocol'=>'suspended RITE/AOT frame chain; no eager collection'}
    end
    def handler(op)
      code=super
      return code unless @enum_continuation
      ending=' (local.set $target) (local.set $value) (local.set $status)'
      cursor=0
      while (finish=code.index(ending,cursor))
        at=finish-1;depth=0
        loop do
          depth+=1 if code[at]==')';depth-=1 if code[at]=='('
          break if depth==0
          at-=1;raise Unsupported,'continuation call marker changed' if at<0
        end
        call=code[at...finish]
        raise Unsupported,'continuation result is not a call' unless call.start_with?('(call ')
        status=if call.start_with?('(call $vm_send ') && %w[SENDB SSENDB].include?(op)
          '(if (result i32) (i32.eq (global.get $vm_resume_status) (i32.const 3)) (then (i32.const 0)) (else (global.get $vm_resume_status)))'
        else '(global.get $vm_resume_status)' end
        replacement="(if (result i32 i64 i64) (global.get $vm_replay) (then (global.set $vm_replay (i32.const 0)) #{status} (global.get $vm_resume_value) (global.get $vm_resume_target)) (else #{call}))"
        code=code[0...at]+replacement+code[finish..];cursor=at+replacement.length+ending.length
      end
      code
    end
    def runtime_template
      super # VMInterpreter binds continuation entry and event handling.
    end




















    def generic_value_runtime_wat
      wat=super
      return wat unless @enum_continuation
      return wat+continuation_runtime_wat if @enum_continuation_runtime_ir_applied
      marker='(if (i32.eq (i32.load offset=40 (local.get $p)) (i32.const 1)) (then'
      yield_code='(if (i32.eq (i32.load offset=40 (local.get $p)) (i32.const 2)) (then (local.set $tuple (call $new_array (local.get $argc))) (memory.copy (call $vm_array_data (local.get $tuple)) (local.get $argv) (i32.mul (local.get $argc) (i32.const 8))) (return (i32.const 7) (local.get $tuple) (i64.const 0)))) '
      raise Unsupported,'native Proc callback marker changed' unless wat.include?(marker)
      wat=wat.sub(marker,yield_code+marker)
      marker="(if (i32.eq (local.get $name) #{sid('arity')}) (then (return (i32.const 0) (i64.const 9) (i64.const 0))))"
      metadata="(if (i32.eq (i32.load offset=40 (local.get $p)) (i32.const 2)) (then (if (i32.eq (local.get $name) #{sid('arity')}) (then (return (i32.const 0) (i64.const -7) (i64.const 0)))) (if (i32.eq (local.get $name) #{sid('lambda?')}) (then (return (i32.const 0) (i64.const 2) (i64.const 0)))))) "
      raise Unsupported,'native Proc metadata marker changed' unless wat.include?(marker)
      wat=wat.sub(marker,metadata+marker)
      marker=' (if (i32.eqz (i32.load offset=64 (local.get $p))) (then'
      # vm_send resolves singleton methods and native callbacks too. Testing
      # only the ordinary class table here misses object-specific #each.
      route='(return (call $vm_coroutine_next (local.get $p) (local.get $name) (local.get $parent))) '
      raise Unsupported,'native Enumerator step marker changed' unless wat.include?(marker)
      wat=wat.sub(marker,route+marker)
      start=wat.index(' (local.set $n (i32.load offset=32 (i32.wrap_i64 (local.get $sequence))))',wat.index('(func $vm_native_hash_send '))
      finish=wat.index('(func $vm_native_send ',start)
      wat=wat[0...start]+' (call $vm_hash_iteration (local.get $self) (local.get $sequence) (local.get $block) (local.get $parent) (i32.const 0) (i32.const 0)))'+"\n"+wat[finish..]
      wat+continuation_runtime_wat
    end
  end
  GenericGenerator.prepend(EnumeratorContinuation)
end
