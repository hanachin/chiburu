# frozen_string_literal: true
require_relative 'block_argument_flow'
require_relative 'closure_values'
module ChiburuPrototype
  # Ordinary method dispatch passes strict=1 to vm_enter. With a proved empty
  # positional channel and no keyword promotion, required formals reject the
  # entry before any body instruction. Loose Proc/Closure entries stay TOP.
  class StrictMethodArityPrefix
    def initialize(snapshot)
      @records=snapshot.fetch('ireps',[]).to_h { |r|[r['id'],r] }
      @cfg=CallableBodyClosure.new(snapshot)
      @operands=BlockArgumentFlow.new(snapshot)
    end
    def prove(record:,argument_context:,ordinary_method_entry:,runtime_bound:)
      return nil unless runtime_bound == true && ordinary_method_entry == true &&
        record.is_a?(Hash) && @records[record['id']].equal?(record) && record['catch_handlers']==[]
      return nil unless argument_context.is_a?(Hash) && argument_context['present']==false &&
        argument_context['names'].nil? && argument_context['keywords']=='none'
      if argument_context.key?('following')
        following=argument_context['following']
        return nil unless following.is_a?(Hash) && following['present']!=true && following['names'].nil?
      end
      scope=@cfg.analyze_record(record)
      return nil unless scope.complete? && @operands.send(:validate_frame,record)[:valid] &&
        @operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      first=record['instructions'].first
      return nil unless first && first['op']=='ENTER' && first['args'].is_a?(Array) && first['args'].length==1 &&
        !first.key?('core_operation') && !first.key?('core_fixed')
      aspec=first['args'][0]
      return nil unless aspec.is_a?(Integer) && aspec.between?(0,0x00ff_ffff)
      spec=ClosureValues::PositionalEntry.decode(aspec)
      return nil if spec[:block]==1 && spec[:no_block]==1
      slots=1+spec[:required]+spec[:optional]+spec[:rest]+spec[:post]+spec[:block]+
        ((aspec & 126)!=0 ? 1 : 0)
      return nil unless slots<=record['nlocals'] && slots<=record['nregs']
      error=ClosureValues::PositionalEntry.arity_error(spec,0,strict:true)
      return nil unless error
      {'site'=>{'irep'=>record['id'],'pc'=>first['pc'],'op'=>'ENTER'},
        'normal_reachable_indices'=>[0],'given_positional'=>0,
        'minimum_positional'=>spec[:required]+spec[:post],
        'reason'=>error,'exception'=>'ArgumentError',
        'exception_path'=>'preserved; no handlers in this body',
        'dependency'=>'ordinary strict method entry and empty positional/no-keyword channels; independent of lookup world',
        'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError, SystemStackError
      nil
    end
  end
end
