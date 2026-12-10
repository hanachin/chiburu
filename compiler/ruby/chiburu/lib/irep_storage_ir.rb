# frozen_string_literal: true
require_relative 'irep_flow_ir'
module ChiburuPrototype
  module ModuleIR
    class IREPStorage < IREPFlow
      SUPPORTED=%w[FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB CORECALL CORESELF RESCUE HASH STRING ARRAY ARRAY2 RANGE_INC RANGE_EXC GETUPVAR SETUPVAR BLOCK BLKPUSH].freeze
      def self.supported?(op) = SUPPORTED.include?(op)
      attr_reader :continuation
      def initialize(opcode,operands,continuation:false,origin:{})
        raise Invalid,'invalid continuation setting' unless [true,false].include?(continuation)
        @continuation=continuation
        super(opcode,operands,origin:origin)
      end
      private
      def completion(invocation)
        if continuation
          invocation=node(:if,node(:global_get,arguments:[Ref.new(:global,'vm_replay')]),bodies:[[
            node(:global_set,i32(0),arguments:[Ref.new(:global,'vm_replay')]),
            *%w[vm_resume_status vm_resume_value vm_resume_target].map { |name| node(:global_get,arguments:[Ref.new(:global,name)]) }
          ],[invocation]],results:%i[i32 i64 i64])
        end
        [invocation,node(:local_set,arguments:[:target]),node(:local_set,arguments:[:value]),node(:local_set,arguments:[:status]),
          node(:if,get(:status),bodies:[[node(:br,arguments:[:event])]])]
      end
      def address(index) = node(:i32_add,get(:regs),node(:i32_mul,index,i32(8)))
      def register(index) = node(:i64_load,address(index),arguments:[0,8])
      def store(index,value) = node(:i64_store,address(i32(index)),value,arguments:[0,8])
      def build
        a,b,c=operands
        case opcode
        when 'FIXEDCALL','FIXEDSELF','FIXEDCALLB','FIXEDSELFB','CORECALL','CORESELF'
          receiver=opcode.include?('SELF') ? get(:self) : reg(a)
          argv=address(node(:i32_add,i32(a),i32(1)))
          invocation=if opcode.start_with?('FIXED')
            block=opcode.end_with?('B') ? register(node(:i32_add,i32(a),node(:i32_add,i32(1),i32(c)))) : i64(0)
            call('core_fixed_send',i32(b),receiver,argv,i32(c),block)
          else
            call('core_internal_send',i32(b),receiver,argv,i32(c),get(:frame))
          end
          completion(invocation)+[store(a,get(:value))]
        when 'RESCUE' then [store(b,node(:select,i64(6),i64(2),call('vm_is_a',reg(a),reg(b))))]
        when 'HASH'
          key=register(node(:i32_add,i32(a),node(:i32_mul,get(:scratch),i32(2))))
          value=register(node(:i32_add,i32(a),node(:i32_add,node(:i32_mul,get(:scratch),i32(2)),i32(1))))
          body=completion(call('vm_hash_set_at',get(:hash_literal),key,value,get(:frame)))+
            [set(:scratch,node(:i32_add,get(:scratch),i32(1))),node(:br,arguments:[:hash_items])]
          [set(:hash_literal,call('new_hash',i32(0))),set(:scratch,i32(0)),
            node(:loop,arguments:[:hash_items],bodies:[[node(:if,node(:i32_lt_u,get(:scratch),i32(b)),bodies:[body])]]),store(a,get(:hash_literal))]
        when 'STRING' then [store(a,call('vm_string',get(:desc),i32(b)))]
        when 'ARRAY','ARRAY2'
          first=opcode=='ARRAY2' ? b : a; count=opcode=='ARRAY2' ? c : b
          [set(:value,call('new_array',i32(count))),
            node(:memory_copy,call('vm_array_data',get(:value)),address(i32(first)),node(:i32_mul,i32(count),i32(8))),
            store(a,get(:value))]
        when 'RANGE_INC','RANGE_EXC'
          [store(a,call('vm_range_new',reg(a),register(node(:i32_add,i32(a),i32(1))),i32(opcode=='RANGE_EXC' ? 1 : 0)))]
        when 'GETUPVAR' then [store(a,call('vm_upvar',get(:lexical),i32(b),i32(c)))]
        when 'SETUPVAR' then [call('vm_set_upvar',get(:lexical),i32(b),i32(c),reg(a))]
        when 'BLOCK' then [store(a,call('vm_closure',i32(b),get(:self),get(:frame)))]
        when 'BLKPUSH'
          value=node(:if,node(:i32_eqz,node(:i32_and,i32(b),i32(15))),
            bodies:[[get(:block)],[call('vm_enclosing_block',get(:lexical),i32(b))]],results:[:i64])
          [store(a,value)]
        end
      end
    end
  end
end
