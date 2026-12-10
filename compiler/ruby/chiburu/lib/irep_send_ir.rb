# frozen_string_literal: true
require_relative 'irep_flow_ir'
module ChiburuPrototype
  module ModuleIR
    # Ruby sends with packed positional/keyword counts and suspended calls.
    # Replay substitutes the saved completion tuple exactly once; it does not
    # execute the call again. This carries no reachability deletion authority.
    class IREPSend < IREPFlow
      SUPPORTED=%w[SEND SEND0 SSEND SSEND0 SENDB SSENDB BLKCALL].freeze
      attr_reader :normal_nodes, :continuation
      def self.supported?(op) = SUPPORTED.include?(op)
      def initialize(opcode,operands,continuation:,argument_error_class:,type_error_class:,local_jump_class:,call_symbol:,origin:{},call_kind: :normal)
        raise Invalid,'invalid continuation setting' unless [true,false].include?(continuation)
        raise Invalid,'invalid call kind' unless call_kind==:normal || (call_kind==:vcall && %w[SEND0 SSEND0].include?(opcode))
        @call_kind=call_kind; @continuation=continuation
        @errors={argument:argument_error_class,type:type_error_class,local_jump:local_jump_class}.freeze
        (@errors.values+[call_symbol]).each { |id| raise Invalid,'invalid send binding' unless id.is_a?(Integer) && (0...2**32).cover?(id) }
        @call_symbol=call_symbol
        super(opcode,operands,origin:origin)
      end
      private
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name)])
      def address(index) = node(:i32_add,get(:regs),node(:i32_mul,index,i32(8)))
      def register(index) = node(:i64_load,address(index),arguments:[0,8])
      def fail_if(condition,kind)
        node(:if,condition,bodies:[[set(:status,i32(1)),set(:value,call('vm_error',i32(@errors.fetch(kind)))),node(:br,arguments:[:event])]])
      end
      def completion(invocation)
        if continuation
          status=global('vm_resume_status')
          if invocation.arguments.first.id=='vm_send' && %w[SENDB SSENDB].include?(opcode)
            status=node(:if,node(:i32_eq,status,i32(3)),bodies:[[i32(0)],[global('vm_resume_status')]],results:[:i32])
          end
          invocation=node(:if,global('vm_replay'),bodies:[[
            node(:global_set,i32(0),arguments:[Ref.new(:global,'vm_replay')]),status,
            global('vm_resume_value'),global('vm_resume_target')],[invocation]],results:%i[i32 i64 i64])
        end
        [invocation,node(:local_set,arguments:[:target]),node(:local_set,arguments:[:value]),node(:local_set,arguments:[:status]),
          node(:if,get(:status),bodies:[[node(:br,arguments:[:event])]]),
          node(:i64_store,address(i32(operands.first)),get(:value),arguments:[0,8])]
      end
      def build
        a,b,c=operands
        receiver=opcode.start_with?('SSEND') ? get(:self) : register(i32(a))
        selector=if opcode=='BLKCALL'
          i32(@call_symbol)
        else
          node(:i32_load,node(:i32_add,node(:i32_load,get(:desc),arguments:[24,4]),node(:i32_mul,i32(b),i32(4))),arguments:[0,4])
        end
        argc=i32(%w[SEND0 SSEND0].include?(opcode) ? 0 : opcode=='BLKCALL' ? b : c)
        with_block=%w[SENDB SSENDB].include?(opcode)
        block=i64(0)
        if with_block
          keyword=node(:if,node(:i32_eq,node(:i32_and,i32(c),i32(240)),i32(240)),
            bodies:[[i32(1)],[node(:i32_mul,node(:i32_and,node(:i32_shr_u,i32(c),i32(4)),i32(15)),i32(2))]],results:[:i32])
          block=register(node(:i32_add,i32(a),node(:i32_add,i32(1),node(:i32_add,node(:i32_and,i32(c),i32(15)),keyword))))
        end
        normal=[]
        normal << fail_if(node(:i64_eq,receiver,i64(0)),:local_jump) if opcode=='BLKCALL'
        normal.concat(completion(call(@call_kind==:vcall ? 'vm_send_vcall' : 'vm_send',receiver,selector,address(node(:i32_add,i32(a),i32(1))),argc,get(:frame),block)))
        @normal_nodes=normal.freeze
        return with_private_access(normal) if %w[SEND0 SSEND0].include?(opcode)
        array=register(node(:i32_add,i32(a),i32(1)))
        expanded=[fail_if(node(:i32_ne,node(:i32_and,argc,i32(240)),i32(0)),:argument),
          fail_if(node(:i32_ne,call('vm_kind',array),i32(2)),:type)]
        expanded.concat(completion(call('vm_send',receiver,selector,call('vm_array_data',array),
          node(:i32_or,i32(-2147483648),node(:i32_load,node(:i32_wrap_i64,array),arguments:[32,4])),get(:frame),
          with_block ? register(node(:i32_add,i32(a),i32(2))) : i64(0))))
        keyword_words=node(:if,node(:i32_eq,node(:i32_and,argc,i32(240)),i32(240)),
          bodies:[[i32(1)],[node(:i32_mul,node(:i32_shr_u,node(:i32_and,argc,i32(240)),i32(4)),i32(2))]],results:[:i32])
        keyword_block=with_block ? register(node(:i32_add,i32(a),node(:i32_add,i32(2),keyword_words))) : i64(0)
        keyword=completion(call('vm_expanded_keyword_send',receiver,selector,array,argc,address(node(:i32_add,i32(a),i32(2))),get(:frame),keyword_block))
        expanded=[node(:if,node(:i32_and,argc,i32(240)),bodies:[keyword,expanded])]
        with_private_access([node(:if,node(:i32_eq,node(:i32_and,argc,i32(15)),i32(15)),bodies:[expanded,normal])])
      end
      def with_private_access(body)
        opcode.start_with?('SSEND') ? [node(:global_set,i32(1),arguments:[Ref.new(:global,'vm_object_allow_private')]),*body] : body
      end
    end
    class IREPSendWatWriter < IREPFlowWatWriter
      def write(send_ir)
        raise Invalid,'bound send IR required' unless send_ir.instance_of?(IREPSend)
        @send_ir=send_ir
        write_sequence(send_ir.nodes)
      ensure
        @send_ir=nil
      end
      private
      def write_node(node)
        # Keep the old writer's empty optional BLKCALL-guard field. Formatting
        # stays in the writer and is not an executable or metadata IR node.
        prefix=node.equal?(@send_ir.normal_nodes.first) && @send_ir.opcode!='BLKCALL' ? ' ' : ''
        prefix+super
      end
    end
  end
end
