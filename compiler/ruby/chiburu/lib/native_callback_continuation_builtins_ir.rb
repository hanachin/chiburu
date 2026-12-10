# frozen_string_literal: true

module ChiburuPrototype
  # Typed replacement for NativeCallbackContinuation#builtins marker edits.
  # Input and output are folded structural IR nodes; no WAT text is inspected.
  module NativeCallbackContinuationBuiltinsIR
    def builtins_ir
      nodes=super
      return nodes unless @enum_continuation
      @callback_markers_seen={}
      transform_callback_nodes(nodes)
    end

    # Kept as a standalone entry point for focused builder fixtures.
    def builtins_nodes
      nodes=super
      return nodes unless @enum_continuation
      @callback_markers_seen={}
      transform_callback_nodes(nodes)
    end

    private

    def transform_callback_nodes(nodes)
      nested=nodes.map do |node|
        node.merge('children'=>transform_callback_nodes(node.fetch('children',[])),
          'bodies'=>node.fetch('bodies',[]).map{|body|transform_callback_nodes(body)})
      end
      out=[]
      nested.each_with_index do |node,index|
        out << node
        next unless node['op']=='local_set' && node.fetch('arguments')==['s']
        context=callback_context(nested,index)
        if context
          marker=context.fetch(:marker)
          unless @callback_markers_seen[marker]
            out << callback_suspend_node(context.fetch(:suspend))
            @callback_markers_seen[marker]=true
          end
        end
      end
      out
    end

    def callback_context(nodes,index)
      return unless index>=3
      call_index=index-3
      call_node=nodes[call_index]
      first_set=nodes[index-2];second_set=nodes[index-1]
      return unless call_node['op']=='call' && first_set['op']=='local_set' && second_set['op']=='local_set'
      first=first_set.fetch('arguments');second=second_set.fetch('arguments')
      return unless first==['t']
      case call_node.fetch('arguments').fetch(0)
      when 'vm_exec'
        expected=[local_node('id'),local_node('v'),local_node('argv'),local_node('argc'),
          local_node('block'),const_node('i32',0),const_node('i32',1)]
        return unless second==['init_value'] && callback_args_match?(nodes,call_index,call_node,expected)
        {marker:callback_marker_key(nodes,call_index,call_node,expected.length,first_set,second_set),
          suspend:['init_value',local_node('v'),0,const_node('i32',0)]}
      when 'vm_send'
        selector=if call_node.fetch('children',[]).any?
          call_node.fetch('children')[1]
        else
          nodes[call_index-5]
        end
        if second==['init_value'] && callback_args_match?(nodes,call_index,call_node,[
          local_node('v'),const_node('i32',@symbol_ids.fetch('initialize')),local_node('argv'),
          local_node('argc'),local_node('parent'),local_node('block')])
          expected=[local_node('v'),const_node('i32',@symbol_ids.fetch('initialize')),local_node('argv'),
            local_node('argc'),local_node('parent'),local_node('block')]
          {marker:callback_marker_key(nodes,call_index,call_node,expected.length,first_set,second_set),
            suspend:['init_value',local_node('v'),0,const_node('i32',0)]}
        elsif second==['v'] && callback_args_match?(nodes,call_index,call_node,[
          local_node('self'),selector,const_node('i32',0),const_node('i32',0),local_node('parent'),const_node('i64',0)])
          if selector==const_node('i32',@symbol_ids.fetch('to_int'))
            expected=[local_node('self'),selector,const_node('i32',0),const_node('i32',0),local_node('parent'),const_node('i64',0)]
            {marker:callback_marker_key(nodes,call_index,call_node,expected.length,first_set,second_set),
              suspend:['v',const_node('i64',0),3,const_node('i32',0)]}
          elsif selector==const_node('i32',@symbol_ids.fetch('to_str'))
            expected=[local_node('self'),selector,const_node('i32',0),const_node('i32',0),local_node('parent'),const_node('i64',0)]
            {marker:callback_marker_key(nodes,call_index,call_node,expected.length,first_set,second_set),
              suspend:['v',const_node('i64',0),3,const_node('i32',1)]}
          end
        elsif second==['init_value'] && callback_args_match?(nodes,call_index,call_node,[
          load_node('argv'),const_node('i32',@symbol_ids.fetch('__to_str')),const_node('i32',0),
          const_node('i32',0),local_node('parent'),const_node('i64',0)])
          expected=[load_node('argv'),const_node('i32',@symbol_ids.fetch('__to_str')),const_node('i32',0),
            const_node('i32',0),local_node('parent'),const_node('i64',0)]
          {marker:callback_marker_key(nodes,call_index,call_node,expected.length,first_set,second_set),
            suspend:['init_value',local_node('v'),4,const_node('i32',0)]}
        end
      end
    rescue KeyError
      nil
    end

    def callback_args_match?(nodes,call_index,call_node,expected)
      children=call_node.fetch('children',[])
      return children==expected unless children.empty?
      flat=expected.flat_map do |argument|
        if argument['op']=='i64_load' && argument.fetch('children',[]).length==1
          [argument.fetch('children').first,argument.merge('children'=>[])]
        else
          [argument]
        end
      end
      return false if call_index<flat.length
      nodes[(call_index-flat.length)...call_index]==flat
    end

    def callback_marker_key(nodes,call_index,call_node,arity,first_set,second_set)
      args=if call_node.fetch('children',[]).empty?
        nodes[(call_index-arity)...call_index]
      else
        call_node.fetch('children')
      end
      [call_node,args,first_set,second_set]
    end

    def callback_suspend_node(context)
      result,frame,mode,kind=context
      call=folded_node('call',['vm_native_post'],[
        local_node('s'),local_node(result),local_node('t'),frame,
        const_node('i32',mode),kind
      ])
      folded_node('if',[],[folded_node('i32_eq',[],[local_node('s'),const_node('i32',7)])],[[folded_node('return',[],[call])]])
    end

    def folded_node(op,args=[],children=[],bodies=[])
      {'op'=>op,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>[]}
    end
    def local_node(name) = folded_node('local_get',[name])
    def const_node(type,value) = folded_node("#{type}_const",[value])
    def load_node(name) = folded_node('i64_load',[0,8],[local_node(name)])
  end
end
