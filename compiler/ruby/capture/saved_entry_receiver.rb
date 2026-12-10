# frozen_string_literal: true
require_relative 'program'
require_relative '../chiburu/lib/constructor_receiver_flow'
module ChiburuPrototype
 module RubyIR
  # Conditional receiver facts from an owned snapshot, not execution evidence.
  # Writers and reflective mutation are obligations; this grants no selection.
  module SavedEntryReceiver
   module_function
   def analyze(program, field: '@app', selector: 'call')
    raise ArgumentError,'Program required' unless program.instance_of?(Program)
    s=program.snapshot;objects=s.fetch('objects').to_h { |o| [o.fetch('id'),o] }
    root=objects.fetch(s.fetch('root_app_id'))
    ref=root.fetch('ivars',{})[field]
    result={'supported'=>false,'deletion_authority'=>false,'program_digest'=>program.digest,
      'root_object'=>root['id'],'field'=>field,'selector'=>selector,
      'reuse_policy'=>'recompute for each immutable Program; no proof cache'}
    return RubyIR.copy(result.merge('reason'=>'field is not a saved reference')) unless ref.is_a?(Hash) && ref.keys==['ref']
    receiver=objects.fetch(ref.fetch('ref'))
    return RubyIR.copy(result.merge('reason'=>'field is not an ordinary instance')) unless receiver['kind']=='Instance'
    owner=receiver['singleton_class'] || receiver.fetch('class')
    flow=ConstructorReceiverFlow.allocate;flow.instance_variable_set(:@classes,s.fetch('classes'))
    ancestors=flow.send(:constant_ancestors,owner)
    return RubyIR.copy(result.merge('reason'=>'unknown ancestry')) unless ancestors
    mapping=nil;target=nil
    ancestors.each do |name|
     key=name+'#'+selector
     if Array(s['classes'].fetch(name)['undefined_methods']).include?(selector) || s.fetch('method_native_aliases',{}).key?(key)
      return RubyIR.copy(result.merge('reason'=>'undefined or native alias dispatch'))
     end
     id=s.fetch('methods',{})[key] || s.fetch('core_methods',{})[key]
     next unless id
     return RubyIR.copy(result.merge('reason'=>'nonpublic candidate')) unless s.fetch('method_visibility',{}).fetch(key,'public')=='public'
     mapping=key;target=id;break
    end
    return RubyIR.copy(result.merge('reason'=>'native or missing method')) unless target && program.functions.key?(target)
    writes=program.functions.values.flat_map do |f|
     f.instructions.filter_map do |i|
      next unless i.opcode=='SETIV' && f.record.fetch('symbols')[i.operands[1]]==field
      {'instruction'=>i.id,'irep'=>f.record['id']}
     end
    end
    RubyIR.copy(result.merge('supported'=>true,'receiver_object'=>receiver['id'],'receiver_class'=>owner,
      'candidate_mapping'=>mapping,'candidate_irep'=>target,'field_write_sites'=>writes,
      'obligations'=>['prove reachable field writes preserve this receiver',
        'resolve reflective/native mutation and wrapper control/callbacks before narrowing'],
      'snapshot_dependencies'=>%w[root_app_id objects classes methods core_methods method_visibility method_native_aliases]))
   rescue KeyError,TypeError => error
    RubyIR.copy({'supported'=>false,'reason'=>error.class.name,'deletion_authority'=>false})
   end
  end
 end
end
