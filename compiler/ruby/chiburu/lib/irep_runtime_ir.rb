# frozen_string_literal: true
require_relative 'irep_storage_ir'
module ChiburuPrototype
  module ModuleIR
    # Bound Ruby runtime operations. Bindings are resolved once while building
    # the immutable tree; no generator, WAT template or resolver is retained.
    class IREPRuntime < IREPStorage
      SUPPORTED=%w[GETCONST TDEF STRCAT GETIV EQ GETIDX GETMCNST LT ADD ARYCAT SETIDX SETIV EXEC HASHCAT ADDILV CLASS GT SETCONST AREF ALIAS SDEF SUB GETIDX0 SUPER GE SUBI KARG ADDI KEY_P MODULE EXCEPT RAISEIF OCLASS LE GETGV MUL HASHADD SUBILV KEYEND DIV ARGARY SYMBOL SCLASS GETCV LAMBDA SETMCNST SETCV SETGV ARYPUSH APOST ARYSPLAT INTERN ASET DEF GETSV MATCHERR METHOD SETSV TCLASS UNDEF].freeze
      def self.supported?(op) = SUPPORTED.include?(op)
      REPLAY_OPS=%w[STRCAT EQ GETIDX LT ADD ARYCAT SETIDX ADDILV GT SUB GETIDX0 GE SUBI ADDI LE MUL SUBILV DIV ARYSPLAT].freeze
      attr_reader :bound_values
      def initialize(opcode,operands,bindings:,continuation:false,origin:{})
        @resolver=bindings;@bound_values={}
        super(opcode,operands,continuation:continuation && REPLAY_OPS.include?(opcode),origin:origin)
      end
      private
      def binding(kind,name)
        key=[kind,name].freeze
        @bound_values[key] ||= begin
          value=@resolver.call(kind,name)
          raise Invalid,"invalid runtime binding #{key}" unless value.is_a?(Integer) && (0...2**32).cover?(value)
          value
        end
      end
      def bound(kind,name) = i32(binding(kind,name))
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name)])
      def symbol(index) = node(:i32_load,node(:i32_add,node(:i32_load,get(:desc),arguments:[24,4]),node(:i32_mul,index,i32(4))),arguments:[0,4])
      def tagged(value) = node(:i64_or,node(:i64_shl,node(:i64_extend_i32_u,value),i64(3)),i64(3))
      def flag_error(condition,name)
        node(:if,condition,bodies:[[set(:status,i32(1)),set(:value,call('vm_error',bound(:method,name))),node(:br,arguments:[:event])]])
      end
      def result(invocation,store_result:true)
        completion(invocation)+(store_result ? [store(operands.first,get(:value))] : [])
      end
      def send_result(name,receiver,argv,count,store_result:true)
        result(call('vm_send',receiver,bound(:symbol,name),argv,i32(count),get(:frame),i64(0)),store_result:store_result)
      end
      def next_register = register(node(:i32_add,i32(operands.first),i32(1)))
      def next_address = address(node(:i32_add,i32(operands.first),i32(1)))
      def integer?(value) = node(:i64_eq,node(:i64_and,value,i64(7)),i64(1))
      def pending_address(c) = node(:i32_add,node(:i32_load,get(:frame),arguments:[16,4]),node(:i32_mul,i32(c),i32(24)))
      def loop_node(label,condition,body)
        node(:loop,arguments:[label],bodies:[[node(:if,condition,bodies:[body+[set(:scratch,node(:i32_add,get(:scratch),i32(1))),node(:br,arguments:[label])]])]])
      end
      def build
        a,b,c=operands
        case opcode
        when 'GETIV','SETIV'
          result(call('vm_object_ivar',get(:self),symbol(i32(b)),opcode=='SETIV' ? reg(a) : i64(0),i32(opcode=='SETIV' ? 1 : 0)))
        when 'OCLASS' then [store(a,call('vm_class_value',bound(:method,:object_class)))]
        when 'TCLASS' then [store(a,call('vm_class_value',global('vm_target_class')))]
        when 'CLASS','MODULE'
          result(call('vm_object_define_class_checked',reg(a),symbol(i32(b)),opcode=='MODULE' ? i64(0) : next_register,i32(opcode=='MODULE' ? 1 : 0)))
        when 'METHOD' then [store(a,call('vm_closure',i32(b),get(:self),get(:frame)))]
        when 'EXEC' then result(call('vm_object_exec_body',reg(a),i32(b)))
        when 'DEF'
          [call('vm_object_define_method',node(:i32_load,node(:i32_wrap_i64,reg(a)),arguments:[32,4]),symbol(i32(b)),
            node(:i32_load,node(:i32_wrap_i64,next_register),arguments:[32,4]),next_register),store(a,tagged(symbol(i32(b))))]
        when 'TDEF','SDEF'
          owner=opcode=='TDEF' ? global('vm_target_class') : call('vm_object_singleton',reg(a),i32(1))
          [call('vm_object_define_method',owner,symbol(i32(b)),i32(c),i64(0)),store(a,tagged(symbol(i32(b))))]
        when 'SCLASS'
          condition=node(:i32_or,node(:i32_eq,call('vm_kind',reg(a)),i32(12)),node(:i32_or,integer?(reg(a)),node(:i64_eq,node(:i64_and,reg(a),i64(7)),i64(3))))
          [flag_error(condition,:type_error_class),store(a,call('vm_class_value',call('vm_object_singleton',reg(a),i32(1))))]
        when 'ALIAS'
          [call('vm_object_alias',global('vm_target_class'),symbol(i32(a)),symbol(i32(b))),node(:local_set,arguments:[:status]),
            node(:if,get(:status),bodies:[[set(:value,call('vm_name_error',symbol(i32(b)))),node(:br,arguments:[:event])]])]
        when 'UNDEF' then [flag_error(call('vm_object_undef_method',global('vm_target_class'),symbol(i32(a))),:name_error_class)]
        when 'GETCONST' then result(call('vm_object_lexical_constant_checked',global('vm_lexical_class'),symbol(i32(b))))
        when 'GETMCNST' then result(call('vm_object_constant_checked',node(:i32_load,node(:i32_wrap_i64,reg(a)),arguments:[32,4]),symbol(i32(b)),i32(1)))
        when 'SETCONST' then [call('vm_object_set_constant',call('vm_object_variable_owner',global('vm_target_class')),symbol(i32(b)),reg(a))]
        when 'SETMCNST' then [call('vm_object_set_constant',node(:i32_load,node(:i32_wrap_i64,next_register),arguments:[32,4]),symbol(i32(b)),reg(a))]
        when 'LAMBDA'
          [call('vm_object_record_nesting',i32(b),global('vm_object_nesting')),set(:value,call('vm_closure',i32(b),get(:self),get(:frame))),
            node(:i32_store,node(:i32_wrap_i64,get(:value)),i32(1),arguments:[36,4]),store(a,get(:value))]
        when 'GETCV' then result(call('vm_object_class_variable_checked',call('vm_object_variable_owner',global('vm_target_class')),symbol(i32(b)),i32(1)))
        when 'SETCV'
          [set(:status,call('vm_object_set_class_variable',global('vm_target_class'),symbol(i32(b)),reg(a))),
            flag_error(node(:i32_eq,get(:status),i32(2)),:runtime_error_class),flag_error(get(:status),:frozen_error_class)]
        when 'ARGARY'
          [node(:if,node(:i32_and,i32(b),i32(1073741824)),bodies:[[call('vm_object_argary',get(:regs),i32(a),i32(b),get(:desc),get(:block),get(:argv),get(:argc))],[store(a,i64(18))]])]
        when 'SUPER' then result(call('vm_object_super',get(:self),next_address,i32(b),get(:argv),get(:argc),get(:block)))
        when 'GETGV','SETGV','GETSV','SETSV'
          read=%w[GETGV GETSV].include?(opcode)
          invocation=read ? call('vm_backref_special',get(:frame),symbol(i32(b))) : call('vm_backref_set',get(:frame),reg(a))
          scoped=result(invocation,store_result:read)
          if %w[GETSV SETSV].include?(opcode)
            scoped
          else
            presence=bound(:method,:object_global_presence)
            ptr=node(:i32_add,bound(:method,:globals_table),node(:i32_mul,symbol(i32(b)),i32(8)))
            ordinary=[node(:i32_store8,node(:i32_add,presence,symbol(i32(b))),i32(1),arguments:[0,1]),
              read ? store(a,node(:i64_load,ptr,arguments:[0,8])) : node(:i64_store,ptr,reg(a),arguments:[0,8])]
            [node(:if,node(:i32_eq,symbol(i32(b)),bound(:symbol,'$~')),bodies:[scoped,ordinary])]
          end
        when 'INTERN' then [store(a,call('vm_string_intern',reg(a)))]
        when 'SYMBOL' then [store(a,call('vm_string_intern',call('vm_string',get(:desc),i32(b))))]
        when 'STRCAT' then send_result('to_s',next_register,i32(0),0,store_result:false)+[store(a,call('string_concat',reg(a),get(:value)))]
        when 'ADD','SUB','EQ','LT','LE','GT','GE','ADDI','ADDILV','SUBI','SUBILV','MUL','DIV'
          name={'EQ'=>'==','LT'=>'<','LE'=>'<=','GT'=>'>','GE'=>'>=','MUL'=>'*','DIV'=>'/'}.fetch(opcode){opcode.start_with?('SUB') ? '-' : '+'}
          if opcode.end_with?('I','ILV')
            literal=node(:i64_or,node(:i64_shl,node(:i64_extend_i32_u,i32(opcode.end_with?('ILV') ? c : b)),i64(3)),i64(1))
            [set(:scratch,call('alloc',i32(8))),node(:i64_store,get(:scratch),literal,arguments:[0,8])]+send_result(name,reg(a),get(:scratch),1)
          elsif opcode=='DIV'
            [node(:if,node(:i32_and,integer?(reg(a)),integer?(next_register)),bodies:[result(call('vm_integer_divide',reg(a),next_register)),send_result(name,reg(a),next_address,1)])]
          else send_result(name,reg(a),next_address,1)
          end
        when 'GETIDX','GETIDX0'
          receiver=opcode=='GETIDX0' ? reg(b) : reg(a);key=opcode=='GETIDX0' ? i64(1) : next_register
          native=result(call('vm_native_hash_get',receiver,key,get(:frame)))
          fallback=[set(:scratch,call('alloc',i32(8))),node(:i64_store,get(:scratch),key,arguments:[0,8])]+send_result('[]',receiver,get(:scratch),1)
          array=node(:if,node(:i32_and,node(:i32_eq,call('vm_kind',receiver),i32(2)),integer?(key)),bodies:[[store(a,call('app_array_get',receiver,key))],fallback])
          inner=node(:if,node(:i32_eq,call('vm_kind',receiver),i32(3)),bodies:[native,[array]])
          [node(:if,node(:i32_eq,call('vm_kind',receiver),i32(3)),bodies:[native,[inner]])]
        when 'SETIDX'
          condition=node(:i32_or,node(:i32_eq,call('vm_kind',reg(a)),i32(3)),node(:i32_and,node(:i32_eq,call('vm_kind',reg(a)),i32(2)),integer?(next_register)))
          [node(:if,condition,bodies:[result(call('vm_index_set_dispatch',reg(a),next_address,i32(2))),send_result('[]=',reg(a),next_address,2)])]
        when 'ARYSPLAT' then result(call('vm_splat',reg(a),get(:frame)))
        when 'ARYCAT'
          completion(call('vm_splat',next_register,get(:frame)))+[store(a,call('vm_add',node(:if,node(:i64_eqz,reg(a)),bodies:[[call('new_array',i32(0))],[reg(a)]],results:[:i64]),get(:value)))]
        when 'ARYPUSH'
          item=register(node(:i32_add,i32(a),node(:i32_add,get(:scratch),i32(1))))
          [set(:scratch,i32(0)),loop_node(:array_push,node(:i32_lt_u,get(:scratch),i32(b)),[node(:drop,call('app_array_push',reg(a),item))])]
        when 'HASHADD'
          key=register(node(:i32_add,i32(a),node(:i32_add,node(:i32_mul,get(:scratch),i32(2)),i32(1))))
          val=register(node(:i32_add,i32(a),node(:i32_add,node(:i32_mul,get(:scratch),i32(2)),i32(2))))
          [set(:scratch,i32(0)),loop_node(:hash_add,node(:i32_lt_u,get(:scratch),i32(b)),completion(call('vm_hash_set_at',reg(a),key,val,get(:frame))))]
        when 'HASHCAT' then completion(call('vm_core_hash_merge',reg(a),next_address,i32(1)))
        when 'AREF' then [store(a,call('vm_assignment_ref',reg(b),i32(c)))]
        when 'ASET'
          literal=node(:i64_or,node(:i64_shl,node(:i64_extend_i32_u,i32(c)),i64(3)),i64(1))
          [flag_error(node(:i32_ne,call('vm_kind',reg(b)),i32(2)),:type_error_class),
            flag_error(node(:i32_and,node(:i32_load,node(:i32_wrap_i64,reg(b)),arguments:[4,4]),i32(1)),:frozen_error_class),
            node(:drop,call('app_array_set',reg(b),literal,reg(a)))]
        when 'APOST' then [call('vm_assignment_post',get(:regs),i32(a),i32(b),i32(c))]
        when 'EXCEPT'
          [set(:pending,pending_address(c)),store(a,node(:if,node(:i32_load,get(:pending),arguments:[0,4]),bodies:[[node(:i64_load,get(:pending),arguments:[8,8])],[i64(0)]],results:[:i64])),
            node(:if,node(:i32_eq,node(:i32_load,get(:pending),arguments:[0,4]),i32(1)),bodies:[[node(:i32_store,get(:pending),i32(0),arguments:[0,4])]])]
        when 'RAISEIF'
          [set(:pending,pending_address(c)),set(:status,node(:i32_load,get(:pending),arguments:[0,4])),set(:value,node(:i64_load,get(:pending),arguments:[8,8])),
            set(:target,node(:i64_load,get(:pending),arguments:[16,8])),node(:i32_store,get(:pending),i32(0),arguments:[0,4]),
            node(:if,node(:i32_and,node(:i32_eqz,get(:status)),node(:i64_ne,reg(a),i64(0))),bodies:[[set(:status,i32(1)),set(:value,reg(a)),set(:target,i64(0))]]),
            node(:if,get(:status),bodies:[[node(:br,arguments:[:event])]])]
        when 'MATCHERR'
          [node(:if,node(:i32_or,node(:i64_eqz,reg(a)),node(:i64_eq,reg(a),i64(2))),bodies:[[
            set(:status,i32(1)),set(:value,call('vm_exception_new',bound(:class,'NoMatchingPatternError'),call('string_copy',bound(:field,:pattern_error_text),i32(19)),i32(1),i64(0),i64(0))),
            set(:target,i64(0)),node(:br,arguments:[:event])]])]
        when 'KARG','KEY_P'
          check=opcode=='KARG' ? [flag_error(node(:i64_eqz,call('vm_keyword',get(:desc),get(:regs),i32(b),i32(0))),:argument_error_class)] : []
          check+[store(a,call('vm_keyword',get(:desc),get(:regs),i32(b),i32(opcode=='KARG' ? 1 : 0)))]
        when 'KEYEND' then [flag_error(call('vm_keywords_left',get(:desc),get(:regs)),:argument_error_class)]
        else raise Invalid,"unimplemented runtime operation #{opcode}"
        end
      ensure
        @resolver=nil
        @bound_values.freeze
      end
    end
    class IREPRuntimeWatWriter < IREPFlowWatWriter
      def write(flow)
        return super unless flow.opcode=='GETSV'
        parts=flow.nodes.map { |n| write_node(n) }
        parts[0...-1].join(' ')+parts.last
      end
      private
      def write_node(n)
        return n.children.map { |child| write_node(child) }.join(' ')+' drop' if n.op==:drop
        super
      end
    end
  end
end
