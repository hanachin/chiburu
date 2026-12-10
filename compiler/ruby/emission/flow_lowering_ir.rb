# frozen_string_literal: true
require_relative '../chiburu/lib/irep_flow_ir'
module ChiburuPrototype
  # Lower the same owned flow tree and label environment into one output
  # array. Only control bodies need their own final instruction arrays.
  module FlowLoweringIR
    private

    def lower_node(node,locals,event_depth,memory,nesting,labels=[])
      append_flow_node(node,locals,event_depth,memory,nesting,labels,[])
    end

    def append_flow_node(node,locals,event_depth,memory,nesting,labels,output)
      arguments=case node.op
      when :local_get,:local_set
        index=locals.fetch(node.arguments.first){raise ModuleIR::Invalid,"missing local #{node.arguments.first}"}
        raise ModuleIR::Invalid,'invalid local index' unless index.is_a?(Integer) && index>=0
        [index]
      when :br,:br_if
        if node.arguments.first==:event
          raise ModuleIR::Invalid,'missing event label' if event_depth.nil?
          [event_depth+nesting]
        else
          depth=labels.index(node.arguments.first)
          raise ModuleIR::Invalid,'unknown branch label' unless depth
          [depth]
        end
      when :loop,:block then ModuleIR::EMPTY_ARRAY
      when :memory_copy then [memory,memory]
      when :memory_fill then [memory]
      else
        ModuleIR::Instruction::MEMORY.key?(node.op) ? [memory,*node.arguments] : node.arguments
      end
      node.children.each{|child|append_flow_node(child,locals,event_depth,memory,nesting,labels,output)}
      bodies=if node.bodies.empty?
        ModuleIR::EMPTY_ARRAY
      else
        node.bodies.map do |body|
          lowered=[]
          nested_labels=[node.arguments.first,*labels]
          body.each{|child|append_flow_node(child,locals,event_depth,memory,nesting+1,nested_labels,lowered)}
          lowered
        end
      end
      output << ModuleIR::Instruction.new(node.op,arguments:arguments,bodies:bodies,results:node.results,origin:origin)
    end
  end
  ModuleIR::IREPFlow.prepend(FlowLoweringIR)
end
