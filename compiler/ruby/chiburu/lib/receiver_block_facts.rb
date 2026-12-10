# frozen_string_literal: true
module ChiburuPrototype
  module ReceiverBlockFacts
    # The Proc identity is the RITE body. Captures remain separate from call
    # arguments: a block's self is its defining self, never the Proc object.
    def block_value(id)
      AnalysisFact.known([{'class'=>'Proc','kind'=>'instance','block_irep'=>id}])
    end
    def block_targets(value,method)
      return nil unless method=='call' && types(value)&.all?{|f|!lookup(dispatch_class(f),method) && (f['class']!='Proc' || f['block_irep'])}
      # Nil and other native non-Proc receivers raise instead of invoking a
      # block. They must not erase the known Proc branch of a CFG union.
      types(value).filter_map{|f|f['block_irep']}.uniq
    end
    def block_parameters(record)
      spec=record['instructions'].first&.dig('args',0)
      return [] unless spec && record['instructions'].first['op']=='ENTER'
      (1..(((spec>>18)&31)+((spec>>13)&31))).to_a
    end
    def seed_block_arguments(id,captured)
      block_parameters(@records.fetch(id)).each{|slot|captured[slot]=@block_inputs.fetch(id,{}).fetch(slot){AnalysisFact.pending("return:#{id}")}}
      captured
    end
    def bind_block_arguments(id,arguments,count)
      record=@records.fetch(id)
      incoming=argument_entry?(record,count) ? arguments.dup : block_parameters(record).to_h{|slot|[slot,unknown('unmodeled-block-argument-layout')]}
      complete_optional_slots(record,incoming,count) if count && argument_entry?(record,count)
      incoming[-3]=integer_constant(count) if count
      @block_inputs[id]=join_regs(@block_inputs[id],incoming)
      @block_captures.fetch(id,{}).merge(incoming)
    end
    def block_control_escape?(value)
      queue=(types(value)||[]).filter_map{|f|f['block_irep']};seen=[]
      until queue.empty?
        id=queue.shift;next if seen.include?(id);seen<<id
        record=@records.fetch(id)
        return true if record['instructions'].any?{|ins|%w[BREAK RETURN_BLK].include?(ins['op'])}
        queue.concat(record.fetch('children',[]))
      end
      false
    end
    def enum_step_result(receiver,method,returns,record,instruction)
      return nil unless %w[next next_values peek peek_values].include?(method)
      descriptors=types(receiver)
      return nil unless descriptors && !descriptors.empty? && descriptors.all?{|f|f['class']=='Enumerator' && f['enum_receiver'] && f['enum_methods'] && !lookup(dispatch_class(f),method)}
      values=[]
      descriptors.each do |descriptor|
        descriptor['enum_receiver'].each do |bound|
          return nil unless %w[Array String].include?(bound['class'])
          descriptor['enum_methods'].each do |target|
            key=lookup(dispatch_class(bound),target)
            original=@snapshot.fetch('native_enum_step_definitions',{})[key]
            return nil unless original && original==@methods[key]
          end
          helper=lookup(dispatch_class(bound),'__array_enum_step')
          return nil unless helper
          id=@methods.fetch(helper)
          values<<array_field(returns.fetch(id){AnalysisFact.pending("return:#{id}")},0)
        end
      end
      result=values.reduce(bottom){|x,y|union(x,y)}
      return result if %w[next peek].include?(method)
      array_value("enum-yield-values:#{record['id']}:#{instruction['pc']}",result,fields:[result])
    end
    def escape_block_arguments(value)
      (types(value)||[]).filter_map{|f|f['block_irep']}.each do |id|
        bind_block_arguments(id,{},nil)
      end
    end
  end
end
