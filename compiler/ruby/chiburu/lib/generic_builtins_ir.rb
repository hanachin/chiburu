# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_instruction_tree_adapter'

module ChiburuPrototype
  module ModuleIR
    # Complete typed equivalent of GenericGenerator#builtins. It emits the
    # folded-node sequence consumed by generic_runtime's builtins splice.
    module GenericGeneratorBuiltinsIR
      LOCAL_INDEX = {self:0,name:1,argv:2,argc:3,parent:4,block:5,id:6,p:7,kind:8,init_value:9,v:10,s:11,t:12}.freeze
      LOCAL_NAMES = LOCAL_INDEX.to_h { |name,index| [index,name.to_s] }.freeze

      def builtins_ir
        @emitted_builtins = []
        nodes = []
        %w[call === yield].each { |selector| nodes.concat(arm(selector, proc_call)) }
        nodes.concat(arm('to_proc', kind_arm(10, result(get(:self)))))
        %w[send public_send __send__].each { |selector| nodes.concat(arm(selector, reflective_send)) }
        nodes.concat(arm('new', new_builtin))
        nodes.concat(arm('initialize', initialize_builtin))
        nodes.concat(arm('block_given?', result(select(c64(6), c64(2), call('vm_lexical_block_given', get(:parent))))))
        %w[push << append prepend concat replace initialize_copy unshift shift].each do |name|
          nodes.concat(arm(name, array_change(name)))
        end
        nodes.concat(arm('class', result(call('vm_class_value', call('vm_class', get(:self))))))
        nodes.concat(arm('freeze', freeze_builtin))
        nodes.concat(arm('frozen?', result(frozen_value)))
        nodes.concat(arm('encode!', encode_builtin))
        %w[first last at slice clear delete_at pop].each { |name| nodes.concat(arm(name, array_read(name))) }
        nodes.concat(arm('read', host_read))
        nodes.concat(arm('raise', raise_builtin))
        nodes.concat(arm('equal?', result(select(c64(6), c64(2), eq64(get(:self), load64(get(:argv)))))))
        nodes.concat(arm('+', result(call('vm_add', get(:self), load64(get(:argv))))))
        nodes.concat(arm('*', result(call('vm_int_multiply', get(:self), load64(get(:argv))))))
        nodes.concat(arm('<=>', result(call('vm_scalar_compare', get(:self), load64(get(:argv))))))
        nodes.concat(arm('-', result(call('int_sub', get(:self), load64(get(:argv))))))
        nodes.concat(arm('==', equality_builtin))
        nodes.concat(arm('===', case_equal_builtin))
        nodes.concat(arm('hash', hash_builtin))
        %w[< <= > >=].each_with_index { |name,index| nodes.concat(arm(name, result(call('vm_compare', c32(index), get(:self), load64(get(:argv)))))) }
        nodes.concat(arm('[]', index_get_builtin))
        nodes.concat(arm('[]=', index_set_builtin))
        nodes.concat(arm('to_s', to_s_builtin))
        %w[length size bytesize].each { |name| nodes.concat(arm(name, length_builtin)) }
        nodes.concat(arm('is_a?', result(select(c64(6), c64(2), call('vm_is_a', get(:self), load64(get(:argv)))))))
        nodes.concat(arm('nil?', result(select(c64(6), c64(2), eqz64(get(:self))))))
        nodes.concat(arm('message', message_builtin))
        nodes.freeze
      end

      def builtins_nodes
        NativeInstructionTreeAdapter.sequence(builtins_ir, locals: LOCAL_NAMES)
      end

      private

      def arm(name, body)
        return [] if @trim && !@dynamic_names && !@required_builtins.include?(name)
        @emitted_builtins << name
        [get(:name), c32(symbol_id(name)), ins(:i32_eq), Instruction.new(:if, bodies:[body], results:[])]
      end
      def result(value) = [c32(0), *value, c64(0), ins(:return)]
      def kind_arm(kind, body) = [get(:kind), c32(kind), ins(:i32_eq), Instruction.new(:if, bodies:[body], results:[])]
      def ret(status,value,target) = [*status,*value,*target,ins(:return)]
      def get(name) = Instruction.new(:local_get, arguments:[LOCAL_INDEX.fetch(name.to_sym)])
      def set(name,value) = [*value,Instruction.new(:local_set,arguments:[LOCAL_INDEX.fetch(name.to_sym)])]
      def c32(value) = Instruction.new(:i32_const,arguments:[value])
      def c64(value) = Instruction.new(:i64_const,arguments:[value])
      def ins(op) = Instruction.new(op)
      def call(id,*args) = [*args.flat_map { |arg| arg.is_a?(Array) ? arg : [arg] },Instruction.new(:call,arguments:[Ref.new(:function,id)])]
      def symbol_id(name) = @symbol_ids.fetch(name)
      def eq64(a,b) = [*a,*b,ins(:i64_eq)]
      def eqz64(a) = [*a,ins(:i64_eqz)]
      def select(if_true,if_false,condition) = [*if_true,*if_false,*condition,ins(:select)]
      def load32(address,offset=0) = [*address,Instruction.new(:i32_load,arguments:[Ref.new(:memory,'linear_memory'),offset,4])]
      def load64(address,offset=0) = [*address,Instruction.new(:i64_load,arguments:[Ref.new(:memory,'linear_memory'),offset,8])]
      def store32(address,value,offset=0) = [*address,*value,Instruction.new(:i32_store,arguments:[Ref.new(:memory,'linear_memory'),offset,4])]
      def store64(address,value,offset=0) = [*address,*value,Instruction.new(:i64_store,arguments:[Ref.new(:memory,'linear_memory'),offset,8])]
      def proc_call
        kind_arm(10, ret([],call('vm_exec',*load32(get(:p),32),*load64(get(:p),40),get(:argv),get(:argc),c64(0),*wrap(load64(get(:p),48)),*and32(load32(get(:p),36),c32(1))),[]))
      end
      def offset(base,n) = [*base,c32(n),ins(:i32_add)]
      def wrap(expr) = [*expr,ins(:i32_wrap_i64)]
      def and32(a,b) = [*a,*b,ins(:i32_and)]
      def reflective_send
        nodes = [get(:argc),c32(15),ins(:i32_and),ins(:i32_eqz),Instruction.new(:if,bodies:[ret(c32(1),call('vm_error',c32(argument_error_class)),c64(0))],results:[])]
        nodes.concat(ret([],call('vm_send',get(:self),call('vm_name',load64(get(:argv))),offset(get(:argv),8),[*get(:argc),c32(1),ins(:i32_sub)],get(:parent),get(:block)),[]))
      end
      def new_builtin
        body=[]
        classptr=load32(get(:p),32)
        flags=[*classptr,*call('vm_object_class_flags'),c32(2),ins(:i32_and),c32(0),ins(:i32_ne)]
        body.concat([*and32(kind_is(11),flags),Instruction.new(:if,bodies:[ret(c32(1),call('vm_error',c32(type_error_class)),c64(0))],results:[])])
        has_array=call('vm_object_class_has_base',*classptr,c32(array_class))
        # Multi-value array constructor call is assigned into the VM's s/v/t locals.
        array_branch = [*get(:argv),*get(:argc),*get(:block),call_node('vm_array_new'),
          *%i[t v s].map { |name| Instruction.new(:local_set,arguments:[LOCAL_INDEX.fetch(name)]) },
          get(:s),Instruction.new(:if,bodies:[ret(get(:s),get(:v),get(:t))],results:[]),
          *store32(wrap(get(:v)),load32(get(:p),32),8),
          *result(get(:v))]
        body.concat([*and32(kind_is(11),has_array),Instruction.new(:if,bodies:[array_branch],results:[])])

        instance_branch=[]
        instance_branch.concat(set(:v,call('vm_instance',*classptr)))
        instance_branch.concat(set(:id,call('vm_lookup',*classptr,c32(initialize_symbol))))
        if @snapshot['classes'].key?('Mutex')
          mutex_condition=[*get(:id),c32(0),ins(:i32_lt_s),
            *get(:argc),c32(0),ins(:i32_gt_u),
            *call('vm_class_descendant',*load32(get(:p),32),c32(cid('Mutex'))),
            ins(:i32_and),ins(:i32_and)]
          mutex_error=ret(c32(1),call('vm_native_mutex_arity_error',get(:argc)),c64(0))
          instance_branch.concat([*mutex_condition,Instruction.new(:if,bodies:[mutex_error],results:[])])
        end
        exec_cond=[*get(:id),c32(0),ins(:i32_ge_s)]
        exec_body=[*get(:id),*get(:v),*get(:argv),*get(:argc),*get(:block),c32(0),c32(1),call_node('vm_exec'),
          *%i[t init_value s].map { |name| Instruction.new(:local_set,arguments:[LOCAL_INDEX.fetch(name)]) },
          get(:s),Instruction.new(:if,bodies:[ret(get(:s),get(:init_value),get(:t))],results:[])]
        instance_branch.concat([*exec_cond,Instruction.new(:if,bodies:[exec_body],results:[])])
        array_init_cond=[*get(:id),c32(0),ins(:i32_lt_s),*call('vm_kind',get(:v)),c32(2),ins(:i32_eq),ins(:i32_and)]
        array_init_body=[*c32(1),Instruction.new(:global_set,arguments:[Ref.new(:global,'vm_object_allow_private')]),
          *get(:v),c32(initialize_symbol),*get(:argv),*get(:argc),*get(:parent),*get(:block),call_node('vm_send'),
          *%i[t init_value s].map { |name| Instruction.new(:local_set,arguments:[LOCAL_INDEX.fetch(name)]) },
          get(:s),Instruction.new(:if,bodies:[ret(get(:s),get(:init_value),get(:t))],results:[])]
        instance_branch.concat([*array_init_cond,Instruction.new(:if,bodies:[array_init_body],results:[])])
        instance_branch.concat(result(get(:v)))
        body.concat([*kind_is(11),Instruction.new(:if,bodies:[instance_branch],results:[])])
        body
      end

      def initialize_builtin
        kind_arm(2,[
          *and32(load32(get(:p),4),c32(1)),
          Instruction.new(:if,bodies:[ret(c32(1),call('vm_error',c32(frozen_error_class)),c64(0))],results:[]),
          *get(:argv),*get(:argc),*get(:block),*get(:self),call_node('vm_array_initialize'),ins(:return)
        ])
      end

      def kind_is(kind) = [*get(:kind),c32(kind),ins(:i32_eq)]
      def call_node(id) = Instruction.new(:call,arguments:[Ref.new(:function,id)])
      def array_change(name)
        body=[]
        if name=='<<'
          body.concat([*get(:argc),c32(1),ins(:i32_ne),Instruction.new(:if,bodies:[ret(c32(1),call('vm_error',c32(argument_error_class)),c64(0))],results:[])])
        end
        body.concat([*kind_is(2),Instruction.new(:if,bodies:[[
          c32(ArrayOperations.change(name)),*get(:self),*get(:argv),*get(:argc),call_node('vm_array_change'),ins(:return)
        ]],results:[])])
        body
      end

      def freeze_builtin
        body=[*get(:p),Instruction.new(:if,bodies:[[
          *store32(get(:p),[*load32(get(:p),4),c32(1),ins(:i32_or)],4)
        ]],results:[])]
        body.concat(result(get(:self)))
      end

      def frozen_value
        frozen_flag=[*load32(get(:p),4),c32(1),ins(:i32_and)]
        [c64(6),c64(2),get(:p),Instruction.new(:if,bodies:[[ *frozen_flag ],[c32(1)]],results:[:i32]),ins(:select)]
      end
      def encode_builtin
        message='String#encode! options or non-UTF-8 encodings are outside the supported no-transcode profile'
        pointer=blob(message.b)
        unsupported=ret(c32(1),call('vm_exception_new',c32(cid('NotImplementedError')),
          call('string_copy',c32(pointer),c32(message.bytesize)),c32(1),c64(0),c64(0)),c64(0))
        frozen=ret(c32(1),call('vm_error',c32(frozen_error_class)),c64(0))
        flags=load32(get(:p),4)
        body=[*get(:kind),c32(1),ins(:i32_eq),Instruction.new(:if,bodies:[[
          get(:argc),Instruction.new(:if,bodies:[unsupported],results:[]),
          *and32(flags,c32(1)),Instruction.new(:if,bodies:[frozen],results:[]),
          *and32(load32(get(:p),4),c32(12)),Instruction.new(:if,bodies:[unsupported],results:[]),
          *result(get(:self))
        ]],results:[])]
        body
      end

      def array_read(name)
        [*kind_is(2),Instruction.new(:if,bodies:[ret([],call('vm_array_builtin',c32(ArrayOperations.read(name)),get(:self),get(:argv),get(:argc)),[])],results:[])]
      end

      def host_read
        condition=[*kind_is(11),*load32(get(:p),32),c32(cid('Host')),ins(:i32_eq),ins(:i32_and)]
        [*condition,Instruction.new(:if,bodies:[ret([],call('host_read',c32(1),load64(get(:argv))),[])],results:[])]
      end

      def raise_builtin
        value = load64(get(:argv))
        pointer = [*get(:v),c64(0),ins(:i64_ne),*get(:v),c64(7),ins(:i64_and),c64(0),ins(:i64_eq),ins(:i32_and)]
        exception_kind = load32(wrap(get(:v)))
        runtime_error = [
          *set(:id,load32(wrap(get(:v)),32)),
          *set(:v,[*get(:argc),c32(2),ins(:i32_ge_u),
            Instruction.new(:if,bodies:[call('new_runtime_error',load64(get(:argv),8)),call('vm_error',get(:id))],results:[:i64])]),
          *store32(wrap(get(:v)),get(:id),8),
          *ret(c32(1),get(:v),c64(0))
        ]
        object_exception = [
          *exception_kind,c32(11),ins(:i32_eq),
          Instruction.new(:if,bodies:[runtime_error],results:[])
        ]
        pointer_body = [
          *exception_kind,c32(7),ins(:i32_eq),
          Instruction.new(:if,bodies:[ret(c32(1),get(:v),c64(0))],results:[]),
          *object_exception
        ]
        [*set(:v,value),*pointer,
          Instruction.new(:if,bodies:[pointer_body],results:[]),
          *ret(c32(1),call('new_runtime_error',get(:v)),c64(0))]
      end

      def equality_builtin
        arg=load64(get(:argv))
        class_branch=[*kind_is(11),Instruction.new(:if,bodies:[result(call('vm_class_eq',get(:self),arg))],results:[])]
        proc_condition=[*kind_is(10),*call('vm_kind',arg),c32(10),ins(:i32_eq),ins(:i32_and)]
        same_proc=[
          *load32(get(:p),32),*load32(wrap(arg),32),ins(:i32_eq),
          *load64(get(:p),40),*load64(wrap(arg),40),ins(:i64_eq),ins(:i32_and),
          *load32(get(:p),48),*load32(wrap(arg),48),ins(:i32_eq),ins(:i32_and)
        ]
        proc_result=result(select(c64(6),c64(2),same_proc))
        proc_branch=[*proc_condition,Instruction.new(:if,bodies:[proc_result],results:[])]
        class_branch+proc_branch+result(call('value_eq',get(:self),arg))
      end

      def case_equal_builtin
        condition=[*get(:kind),c32(11),ins(:i32_ne)]
        [*condition,Instruction.new(:if,bodies:[ret([],call('vm_send',get(:self),c32(symbol_id('==')),get(:argv),get(:argc),get(:parent),c64(0)),[])],results:[])]
      end

      def hash_builtin
        fields=[*load32(get(:p),32),
          *load32(get(:p),48),c32(97),ins(:i32_mul),ins(:i32_xor),
          *load32(get(:p),40),ins(:i32_xor),ins(:i64_extend_i32_u),c64(3),ins(:i64_shl),c64(1),ins(:i64_or)]
        [*kind_is(10),Instruction.new(:if,bodies:[result(fields)],results:[])]
      end

      def index_get_builtin
        class_array=[*kind_is(11),*call('vm_object_class_has_base',*load32(get(:p),32),c32(array_class)),ins(:i32_and)]
        array_constructor=[*set(:v,call('new_array',get(:argc))),
          *store32(wrap(get(:v)),load32(get(:p),32),8),
          *call('vm_array_data',get(:v)),*get(:argv),*get(:argc),c32(8),ins(:i32_mul),
          Instruction.new(:memory_copy,arguments:[Ref.new(:memory,'linear_memory'),Ref.new(:memory,'linear_memory')]),
          *result(get(:v))]
        array_builtin=[*kind_is(2),Instruction.new(:if,bodies:[ret([],call('vm_array_builtin',c32(ArrayOperations.read('[]')),get(:self),get(:argv),get(:argc)),[])],results:[])]
        class_arm=[*class_array,Instruction.new(:if,bodies:[array_constructor],results:[])]
        class_arm+array_builtin+result(call('index_get',get(:self),load64(get(:argv))))
      end

      def index_set_builtin
        frozen_condition=[*kind_is(2),*and32(load32(get(:p),4),c32(1)),ins(:i32_and)]
        frozen_error=ret(c32(1),call('vm_error',c32(cid('FrozenError'))),c64(0))
        frozen_guard=[*frozen_condition,Instruction.new(:if,bodies:[frozen_error],results:[])]
        frozen_guard+result(call('index_set',get(:self),load64(get(:argv)),load64(get(:argv),8)))
      end

      def to_s_builtin
        integer=[*get(:self),c64(7),ins(:i64_and),c64(1),ins(:i64_eq),Instruction.new(:if,bodies:[result(call('app_integer_to_s',get(:self)))],results:[])]
        kind_one=[*kind_is(1),Instruction.new(:if,bodies:[result(get(:self))],results:[])]
        integer+kind_one
      end

      def length_builtin
        condition=[*kind_is(1),*kind_is(2),*kind_is(3),ins(:i32_or),ins(:i32_or)]
        tagged=[*load32(get(:p),32),ins(:i64_extend_i32_u),c64(3),ins(:i64_shl),c64(1),ins(:i64_or)]
        [*condition,Instruction.new(:if,bodies:[result(tagged)],results:[])]
      end

      def message_builtin
        condition=[*kind_is(7),*kind_is(6),ins(:i32_or)]
        [*condition,Instruction.new(:if,bodies:[result(load64(get(:p),32))],results:[])]
      end
    end
  end

  # The legacy GenericGenerator body is maintained as flat ModuleIR
  # instructions for its binary oracle. Runtime extensions consume folded
  # records so their `super` chains can compose without mixed representations.
  module GenericGeneratorBuiltinsIRFoldedAdapter
    def builtins_ir
      base=super
      return base if base.empty? || base.first.is_a?(Hash)
      ModuleIR::NativeInstructionTreeAdapter.sequence(base,locals:ModuleIR::GenericGeneratorBuiltinsIR::LOCAL_NAMES)
    end

    def builtins_nodes
      nodes=builtins_ir
      return nodes if nodes.empty? || nodes.first.is_a?(Hash)
      ModuleIR::NativeInstructionTreeAdapter.sequence(nodes,locals:ModuleIR::GenericGeneratorBuiltinsIR::LOCAL_NAMES)
    end
  end
end
