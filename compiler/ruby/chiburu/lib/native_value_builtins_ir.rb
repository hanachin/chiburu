# frozen_string_literal: true
require_relative 'module_ir'
require_relative 'native_values'

module ChiburuPrototype
  module ModuleIR
    # Structural counterpart for the Hash, native Enumerator and Mutex arms
    # contributed by NativeValueRuntime#builtins.
    module NativeValueBuiltinsIR
      LOCAL_INDEX = {self:0,name:1,argv:2,argc:3,parent:4,block:5,id:6,p:7,kind:8,init_value:9,v:10,s:11,t:12}.freeze

      def builtins_ir
        native = []
        native.concat(integer_division_arm)
        native.concat(array_try_conversion_arm)
        native.concat(float_to_s_arm) if float_text_needed?
        native.concat(scalar_to_s_arm)
        native.concat(hash_value_arm)
        native.concat(integer_eql_arm)
        native.concat(collection_equality_arms)
        native.concat(hash_class_arms)
        native.concat(hash_keyword_arms)
        native.concat(integer_conversion_arm)
        native.concat(enumerator_arm)
        native.concat(simple_hash_arms)
        native.concat(hash_class_creation_arms)
        native.concat(class_name_arms)
        native.concat(numeric_equality_arm)
        native.concat(hash_arms)
        native.concat(class_case_arm)
        native.concat(native_value_send_arms)
        native.concat(native_hash_send_arms)
        previous=super
        return native+previous if previous.empty? || previous.first.is_a?(Instruction)
        NativeInstructionTreeAdapter.sequence(native,locals:LOCAL_INDEX.to_h{|name,index|[index,name.to_s]}) + previous
      end

      private

      def vm_local(name) = Instruction.new(:local_get, arguments:[LOCAL_INDEX.fetch(name)])
      def vm_set(name, value) = [*value,Instruction.new(:local_set,arguments:[LOCAL_INDEX.fetch(name)])]
      def vm_i32(value) = Instruction.new(:i32_const,arguments:[value])
      def vm_i64(value) = Instruction.new(:i64_const,arguments:[value])
      def vm_ins(op) = Instruction.new(op)
      def vm_call(id,*args) = [*args.flat_map { |arg| arg.is_a?(Array) ? arg : [arg] },Instruction.new(:call,arguments:[Ref.new(:function,id)])]
      def vm_load32(base,offset=0) = [*base,Instruction.new(:i32_load,arguments:[Ref.new(:memory,'linear_memory'),offset,4])]
      def vm_load64(base,offset=0) = [*base,Instruction.new(:i64_load,arguments:[Ref.new(:memory,'linear_memory'),offset,8])]
      def vm_store32(base,value,offset=0) = [*base,*value,Instruction.new(:i32_store,arguments:[Ref.new(:memory,'linear_memory'),offset,4])]
      def vm_store64(base,value,offset=0) = [*base,*value,Instruction.new(:i64_store,arguments:[Ref.new(:memory,'linear_memory'),offset,8])]
      def vm_result(value) = [vm_i32(0),*value,vm_i64(0),vm_ins(:return)]
      def vm_return(status,value,target) = [*status,*value,*target,vm_ins(:return)]
      def vm_error_return(klass) = [vm_i32(1),*vm_call('vm_error',vm_i32(klass)),vm_i64(0),vm_ins(:return)]
      def vm_selector(name) = @symbol_ids.fetch(name)
      def vm_arm(name,body)
        [vm_local(:name),vm_i32(vm_selector(name)),vm_ins(:i32_eq),Instruction.new(:if,bodies:[body],results:[])]
      end
      def vm_kind_selector_arm(kind,name,body)
        [*vm_kind_is(kind),vm_local(:name),vm_i32(vm_selector(name)),vm_ins(:i32_eq),vm_ins(:i32_and),Instruction.new(:if,bodies:[body],results:[])]
      end
      def vm_kind_arm(kind,body)
        [vm_local(:kind),vm_i32(kind),vm_ins(:i32_eq),Instruction.new(:if,bodies:[body],results:[])]
      end
      def vm_kind_is(kind) = [vm_local(:kind),vm_i32(kind),vm_ins(:i32_eq)]
      def vm_and32(left,right) = [*left,*right,vm_ins(:i32_and)]
      def vm_or32(left,right) = [*left,*right,vm_ins(:i32_or)]
      def vm_eq64(left,right) = [*left,*right,vm_ins(:i64_eq)]
      def vm_eqz32(value) = [*value,vm_ins(:i32_eqz)]
      def vm_check_arity(n)
        [*vm_local(:argc),vm_i32(n),vm_ins(:i32_ne),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[])]
      end

      def integer_division_arm
        body=[*vm_local(:argc),vm_i32(1),vm_ins(:i32_ne),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[]),
          *vm_call('vm_integer_divide',vm_local(:self),vm_load64(vm_local(:argv))),vm_ins(:return)]
        [*vm_local(:name),vm_i32(vm_selector('/')),vm_ins(:i32_eq),Instruction.new(:if,bodies:[body],results:[])]
      end

      def array_try_conversion_arm
        body=[*vm_local(:argc),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[]),
          *vm_call('vm_core_try_conversion',vm_local(:self),vm_i32(vm_selector('to_ary')),vm_i32(2),vm_local(:parent)),vm_ins(:return)]
        [*vm_local(:name),vm_i32(vm_selector('__array_try_to_ary')),vm_ins(:i32_eq),Instruction.new(:if,bodies:[body],results:[])]
      end

      def float_to_s_arm
        body=[*vm_local(:argc),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[]),
          *vm_result(vm_call('vm_float_bits_text',vm_load64(vm_local(:p),32)))]
        [*vm_local(:name),vm_i32(vm_selector('to_s')),vm_ins(:i32_eq),*vm_kind_is(12),vm_ins(:i32_and),Instruction.new(:if,bodies:[body],results:[])]
      end

      def scalar_to_s_arm
        self_value=vm_local(:self)
        scalar=[*self_value,vm_i64(7),vm_ins(:i64_and),vm_i64(3),vm_ins(:i64_eq)]
        nil_or_false=[*self_value,vm_ins(:i64_eqz)]
        true_value=[*self_value,vm_i64(6),vm_ins(:i64_eq)]
        nested=vm_or32(true_value,scalar)
        nested=vm_or32([*self_value,vm_i64(2),vm_ins(:i64_eq)],nested)
        condition=vm_or32(nil_or_false,nested)
        body=[*vm_local(:argc),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[]),
          *vm_result(vm_call('vm_scalar_text',self_value))]
        [*vm_local(:name),vm_i32(vm_selector('to_s')),vm_ins(:i32_eq),*condition,vm_ins(:i32_and),Instruction.new(:if,bodies:[body],results:[])]
      end

      def integer_eql_arm
        tagged=[*vm_local(:self),vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_eq)]
        arg_tagged=[*vm_load64(vm_local(:argv)),vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_ne)]
        body=vm_check_arity(1)+[*arg_tagged,Instruction.new(:if,bodies:[vm_result(vm_i64(2))],results:[])]
        body.concat([*vm_call('vm_send',vm_local(:self),vm_i32(vm_selector('==')),vm_local(:argv),vm_i32(1),vm_local(:parent),vm_i64(0)),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:t]]),Instruction.new(:local_set,arguments:[LOCAL_INDEX[:v]]),Instruction.new(:local_set,arguments:[LOCAL_INDEX[:s]]),
          *vm_local(:s),Instruction.new(:if,bodies:[vm_return(vm_local(:s),vm_local(:v),vm_local(:t))],results:[]),
          *vm_result([vm_i64(6),vm_i64(2),*vm_local(:v),vm_i64(0),vm_ins(:i64_ne),*vm_local(:v),vm_i64(2),vm_ins(:i64_ne),vm_ins(:i32_and),vm_ins(:select)])])
        [*vm_local(:name),vm_i32(vm_selector('eql?')),vm_ins(:i32_eq),*tagged,vm_ins(:i32_and),Instruction.new(:if,bodies:[body],results:[])]
      end

      def collection_equality_arms
        condition=vm_or32(vm_kind_is(3),vm_kind_is(2))
        %w[== eql?].flat_map do |name|
          body=vm_check_arity(1)+[*vm_call('vm_collection_equal',vm_local(:self),vm_load64(vm_local(:argv)),vm_i32(name=='eql?' ? 1 : 0),vm_local(:parent)),vm_ins(:return)]
          [*vm_and32(condition,[*vm_local(:name),vm_i32(vm_selector(name)),vm_ins(:i32_eq)]),Instruction.new(:if,bodies:[body],results:[])]
        end
      end

      def integer_conversion_arm
        body=vm_check_arity(0)
        tagged=[*vm_local(:self),vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_eq)]
        body.concat([*tagged,Instruction.new(:if,bodies:[vm_result(vm_local(:self))],results:[]),
          *vm_kind_is(12),Instruction.new(:if,bodies:[[ *vm_local(:self),vm_ins(:i32_wrap_i64),Instruction.new(:f64_load,arguments:[Ref.new(:memory,'linear_memory'),32,8]),*vm_call('vm_float_integer'),vm_ins(:return)]],results:[]),
          *vm_call('vm_lookup',vm_call('vm_class',vm_local(:self)),vm_i32(vm_selector('to_int'))),vm_i32(0),vm_ins(:i32_lt_s),Instruction.new(:if,bodies:[vm_error_return(type_error_class)],results:[]),
          *vm_call('vm_send',vm_local(:self),vm_i32(vm_selector('to_int')),vm_i32(0),vm_i32(0),vm_local(:parent),vm_i64(0)),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:t]]),Instruction.new(:local_set,arguments:[LOCAL_INDEX[:v]]),Instruction.new(:local_set,arguments:[LOCAL_INDEX[:s]]),
          *vm_local(:s),Instruction.new(:if,bodies:[vm_return(vm_local(:s),vm_local(:v),vm_local(:t))],results:[]),
          *vm_local(:v),vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_ne),Instruction.new(:if,bodies:[vm_error_return(type_error_class)],results:[]),
          *vm_result(vm_local(:v))])
        [*vm_local(:name),vm_i32(vm_selector('__to_int')),vm_ins(:i32_eq),Instruction.new(:if,bodies:[body],results:[])]
      end

      def simple_hash_arms
        {'has_key?'=>['vm_hash_has_key',true], '__delete'=>['vm_core_hash_delete',false], 'replace'=>['vm_core_hash_replace',false]}.flat_map do |name,(target,with_parent)|
          args=[vm_local(:self),vm_load64(vm_local(:argv))]
          args << vm_local(:parent) if with_parent
          body=vm_check_arity(1)+[*vm_call(target,*args),vm_ins(:return)]
          vm_kind_selector_arm(3,name,body)
        end
      end

      def numeric_equality_arm
        tagged=[*vm_local(:self),vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_eq)]
        arg_tagged=[*vm_load64(vm_local(:argv)),vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_eq)]
        numeric_self=vm_or32(tagged,vm_kind_is(12))
        numeric_arg=vm_or32(arg_tagged,[*vm_call('vm_kind',vm_load64(vm_local(:argv))),vm_i32(12),vm_ins(:i32_eq)])
        number=lambda do |value|
          tagged_value=[*value,vm_i64(7),vm_ins(:i64_and),vm_i64(1),vm_ins(:i64_eq)]
          [*tagged_value,Instruction.new(:if,bodies:[[*value,vm_i64(3),vm_ins(:i64_shr_s),vm_ins(:f64_convert_i64_s)],
            [*value,vm_ins(:i32_wrap_i64),Instruction.new(:f64_load,arguments:[Ref.new(:memory,'linear_memory'),32,8])]],results:[:f64])]
        end
        both_tagged=vm_and32(tagged,arg_tagged)
        equal_values=[*both_tagged,Instruction.new(:if,bodies:[[*vm_local(:self),*vm_load64(vm_local(:argv)),vm_ins(:i64_eq)],
          [*number.call(vm_local(:self)),*number.call(vm_load64(vm_local(:argv))),vm_ins(:f64_eq)]],results:[:i32])]
        bool_value=[vm_i64(6),vm_i64(2),*equal_values,vm_ins(:select)]
        body=[*vm_call('vm_positional_count',vm_local(:argc)),vm_i32(1),vm_ins(:i32_ne),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[]),*numeric_arg,Instruction.new(:if,bodies:[vm_result(bool_value)],results:[])]
        [*vm_and32([*vm_local(:name),vm_i32(vm_selector('==')),vm_ins(:i32_eq)],numeric_self),Instruction.new(:if,bodies:[body],results:[])]
      end

      def hash_class_arms
        class_condition=vm_and32(vm_kind_is(11),[vm_local(:name),vm_i32(vm_selector('[]')),vm_ins(:i32_eq)])
        hash_condition=vm_call('vm_class_descendant',vm_load32(vm_local(:p),32),vm_i32(cid('Hash')))
        hash_new=vm_call('vm_core_hash_create',vm_load32(vm_local(:p),32),vm_local(:argv),vm_local(:argc),vm_local(:parent))
        [*class_condition,Instruction.new(:if,bodies:[[*hash_condition,Instruction.new(:if,bodies:[[ *hash_new,vm_ins(:return) ]],results:[])]],results:[])]
      end

      def hash_keyword_arms
        selector_condition=vm_or32([vm_local(:name),vm_i32(vm_selector('ruby2_keywords_hash')),vm_ins(:i32_eq)],
          [vm_local(:name),vm_i32(vm_selector('ruby2_keywords_hash?')),vm_ins(:i32_eq)])
        hash_condition=vm_call('vm_class_descendant',vm_load32(vm_local(:p),32),vm_i32(cid('Hash')))
        arg_condition=vm_or32(
          [*vm_call('vm_positional_count',vm_local(:argc)),vm_i32(1),vm_ins(:i32_ne)],
          [*vm_local(:argc),vm_i32(4),vm_ins(:i32_shr_u),vm_i32(15),vm_ins(:i32_and),vm_i32(0),vm_ins(:i32_ne)])
        error_check=[*arg_condition,Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[])]
        hash_value=vm_load64(vm_local(:argv))
        load_value=vm_set(:v,hash_value)
        require_hash=[*vm_call('vm_kind',vm_local(:v)),vm_i32(3),vm_ins(:i32_ne),Instruction.new(:if,bodies:[vm_error_return(type_error_class)],results:[])]
        predicate=[*vm_local(:name),vm_i32(vm_selector('ruby2_keywords_hash?')),vm_ins(:i32_eq),
          Instruction.new(:if,bodies:[vm_result([vm_i64(6),vm_i64(2),*vm_load32([*vm_local(:v),vm_ins(:i32_wrap_i64)],68),vm_i32(2),vm_ins(:i32_and),vm_ins(:select)])],results:[])]
        copied=vm_set(:v,vm_call('vm_core_hash_copy',vm_local(:v),vm_i32(0)))
        flags=[*vm_load32([*vm_local(:v),vm_ins(:i32_wrap_i64)],68),vm_i32(2),vm_ins(:i32_or)]
        copy_return=[*copied,*vm_store32([*vm_local(:v),vm_ins(:i32_wrap_i64)],flags,68),*vm_result(vm_local(:v))]
        inner=[*error_check,*load_value,*require_hash,*predicate,*copy_return]
        [*vm_and32(vm_kind_is(11),selector_condition),Instruction.new(:if,bodies:[[ *hash_condition,Instruction.new(:if,bodies:[inner],results:[]) ]],results:[])]
      end

      def hash_value_arm
        body=[]
        body.concat([*vm_local(:argc),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[])])
        body.concat([*vm_call('vm_hash',vm_local(:self),vm_i32(0)),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:t]]),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:v]]),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:s]])])
        target=[*vm_local(:s),Instruction.new(:if,bodies:[[vm_local(:t)],[vm_i64(0)]],results:[:i64])]
        [*vm_local(:name),vm_i32(vm_selector('hash')),vm_ins(:i32_eq),Instruction.new(:if,bodies:[body+vm_return(vm_local(:s),vm_local(:v),target)],results:[])]
      end

      def hash_class_creation_arms
        hash_class_check=vm_call('vm_class_descendant',vm_load32(vm_local(:p),32),vm_i32(cid('Hash')))
        new_body=[*vm_set(:v,vm_call('new_hash',vm_i32(0))),
          *vm_store32([*vm_local(:v),vm_ins(:i32_wrap_i64)],vm_load32(vm_local(:p),32),8),
          *vm_call('vm_send',vm_local(:v),vm_i32(vm_selector('initialize')),vm_local(:argv),vm_local(:argc),vm_local(:parent),vm_local(:block)),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:t]]),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:init_value]]),
          Instruction.new(:local_set,arguments:[LOCAL_INDEX[:s]]),
          *vm_local(:s),Instruction.new(:if,bodies:[vm_return(vm_local(:s),vm_local(:init_value),vm_local(:t))],results:[]),
          *vm_result(vm_local(:v))]
        class_new=[*vm_kind_is(11),vm_local(:name),vm_i32(vm_selector('new')),vm_ins(:i32_eq),vm_ins(:i32_and),
          Instruction.new(:if,bodies:[[*hash_class_check,Instruction.new(:if,bodies:[new_body],results:[])]],results:[])]

        init_body=[]
        init_body.concat([*vm_local(:argc),vm_i32(1),vm_ins(:i32_gt_u),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[])])
        init_body.concat([*vm_load32(vm_local(:p),4),vm_i32(1),vm_ins(:i32_and),Instruction.new(:if,bodies:[vm_error_return(frozen_error_class)],results:[])])
        block_body=[]
        block_body.concat([*vm_local(:argc),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[])])
        block_body.concat([*vm_call('vm_hash_proc_valid',vm_local(:block)),vm_ins(:i32_eqz),Instruction.new(:if,bodies:[vm_error_return(type_error_class)],results:[])])
        block_body.concat(vm_store64(vm_local(:p),vm_i64(0),48))
        block_body.concat(vm_store64(vm_local(:p),vm_local(:block),56))
        block_body.concat(vm_store32(vm_local(:p),vm_i32(1),64))
        no_block_body=[*vm_local(:argc),Instruction.new(:if,bodies:[[
          *vm_load64(vm_local(:argv)),vm_i64(0),vm_ins(:i64_ne),Instruction.new(:if,bodies:[[
            *vm_local(:p),vm_i32(56),vm_i32(48),*vm_load32(vm_local(:p),64),vm_ins(:select),vm_ins(:i32_add),
            *vm_load64(vm_local(:argv)),Instruction.new(:i64_store,arguments:[Ref.new(:memory,'linear_memory'),0,8])
          ]],results:[])
        ]],results:[]) ]
        init_body.concat([*vm_local(:block),vm_i64(0),vm_ins(:i64_ne),Instruction.new(:if,bodies:[block_body,no_block_body],results:[])])
        init_body.concat(vm_result(vm_local(:self)))
        init_condition=[*vm_kind_is(3),vm_local(:name),vm_i32(vm_selector('initialize')),vm_ins(:i32_eq),vm_ins(:i32_and)]
        class_init=[*init_condition,Instruction.new(:if,bodies:[init_body],results:[])]
        class_new+class_init
      end

      def class_name_arms
        class_names=@snapshot.fetch('classes').map do |name,klass|
          address=blob(name.b)
          [*vm_load32(vm_local(:p),32),vm_i32(klass.fetch('id')),vm_ins(:i32_eq),
            Instruction.new(:if,bodies:[vm_result(vm_call('string_copy',vm_i32(address),vm_i32(name.bytesize)))],results:[])]
        end.flatten(1)
        condition=[*vm_kind_is(11),vm_local(:name),vm_i32(vm_selector('to_s')),vm_ins(:i32_eq),vm_ins(:i32_and)]
        [*condition,Instruction.new(:if,bodies:[class_names],results:[])]
      end

      def class_case_arm
        condition=[*vm_kind_is(11),vm_local(:name),vm_i32(vm_selector('===')),vm_ins(:i32_eq),vm_ins(:i32_and)]
        body=[*vm_check_arity(1),*vm_result([*vm_i64(6),vm_i64(2),*vm_call('vm_is_a',vm_load64(vm_local(:argv)),vm_local(:self)),vm_ins(:select)])]
        [*condition,Instruction.new(:if,bodies:[body],results:[])]
      end

      def hash_arms
        arms={
          'rehash'=>[0,-> { vm_call('vm_hash_rehash',vm_local(:self),vm_local(:parent)) }],
          'compare_by_identity?'=>[0,-> { vm_result([vm_i64(6),vm_i64(2),*vm_load32(vm_local(:p),68),vm_i32(1),vm_ins(:i32_and),vm_ins(:select)]) }],
          'compare_by_identity'=>[0,-> { compare_by_identity_body }],
          'dup'=>[0,-> { vm_result(vm_call('vm_core_hash_copy',vm_local(:self),vm_i32(0))) }],
          'clone'=>[0,-> { vm_result(vm_call('vm_core_hash_copy',vm_local(:self),vm_i32(1))) }],
          '__compact'=>[0,-> { vm_call('vm_core_hash_compact',vm_local(:self)) }],
          '__merge'=>[nil,-> { vm_call('vm_core_hash_merge',vm_local(:self),vm_local(:argv),vm_local(:argc)) }],
          'to_hash'=>[0,-> { vm_result(vm_local(:self)) }],
          'to_a'=>[0,-> { vm_call('vm_core_hash_array',vm_local(:self)) }],
          'values_at'=>[nil,-> { vm_call('vm_core_hash_values_at',vm_local(:self),vm_local(:argv),vm_local(:argc),vm_local(:parent)) }],
          'default'=>[nil,-> { vm_call('vm_hash_default',vm_local(:self),vm_local(:argv),vm_local(:argc),vm_local(:parent)) }],
          'default='=>[1,-> { vm_call('vm_hash_set_default',vm_local(:self),vm_load64(vm_local(:argv)),vm_i32(0)) }],
          'default_proc'=>[0,-> { vm_result(vm_load64(vm_local(:p),56)) }],
          'default_proc='=>[1,-> { vm_call('vm_hash_set_default',vm_local(:self),vm_load64(vm_local(:argv)),vm_i32(1)) }],
          'clear'=>[0,-> { vm_call('vm_hash_clear_shift',vm_local(:self),vm_i32(0)) }],
          'shift'=>[0,-> { vm_call('vm_hash_clear_shift',vm_local(:self),vm_i32(1)) }],
          'store'=>[2,-> { vm_call('vm_hash_set',vm_local(:self),vm_load64(vm_local(:argv)),vm_load64(vm_local(:argv),8)) }],
          'empty?'=>[0,-> { vm_result([vm_i64(6),vm_i64(2),*vm_load32(vm_local(:p),32),vm_ins(:i32_eqz),vm_ins(:select)]) }],
          'initialize_copy'=>[1,-> { vm_call('vm_core_hash_replace',vm_local(:self),vm_load64(vm_local(:argv))) }],
          '__pat_values'=>[1,-> { vm_call('vm_hash_pattern',vm_local(:self),vm_load64(vm_local(:argv))) }]
        }
        {'slice'=>0,'except'=>2}.each { |name,mode| arms[name]=[nil,-> { vm_call('vm_hash_subset',vm_local(:self),vm_local(:argv),vm_local(:argc),vm_i32(mode)) }] }
        %w[value? key assoc rassoc].each_with_index { |name,index| arms[name]=[1,-> { vm_call('vm_hash_query',vm_local(:self),vm_load64(vm_local(:argv)),vm_i32(index),vm_local(:parent)) }] }
        arms['has_value?']=arms['value?']
        arms['__except']=[1,-> { vm_call('vm_hash_except_array',vm_local(:self),vm_load64(vm_local(:argv)),vm_local(:parent)) }]
        %w[key? include? member?].each { |name| arms[name]=[1,-> { vm_call('vm_hash_has_key',vm_local(:self),vm_load64(vm_local(:argv)),vm_local(:parent)) }] }
        arms.map do |name,(arity,body)|
          content=[]
          content.concat(vm_check_arity(arity)) if arity
          content.concat(body.call)
          content << vm_ins(:return) unless content.last&.op == :return
          vm_kind_selector_arm(3,name,content)
        end.flatten(1)
      end

      def compare_by_identity_body
        frozen=[*vm_load32(vm_local(:p),4),vm_i32(1),vm_ins(:i32_and),Instruction.new(:if,bodies:[vm_error_return(frozen_error_class)],results:[])]
        inserting=[*vm_call('vm_hash_equal_inserting',vm_local(:self)),Instruction.new(:if,bodies:[vm_error_return(runtime_error_class)],results:[])]
        flags=[*vm_load32(vm_local(:p),68),vm_i32(1),vm_ins(:i32_or)]
        [*frozen,*inserting,*vm_store32(vm_local(:p),flags,68),*vm_result(vm_local(:self))]
      end

      def enumerator_arm
        kind=[*vm_kind_is(3),*vm_or32(vm_kind_is(2),vm_kind_is(1)),vm_ins(:i32_or)]
        selector=[vm_local(:name),vm_i32(vm_selector('to_enum')),vm_ins(:i32_eq)]
        minimum=[*vm_local(:argc),vm_i32(1),vm_ins(:i32_lt_u),Instruction.new(:if,bodies:[vm_error_return(argument_error_class)],results:[])]
        cases=NativeValues::ENUM_METHODS.each_with_index.map do |name,index|
          condition=[*vm_call('vm_name',vm_load64(vm_local(:argv))),vm_i32(vm_selector(name)),vm_ins(:i32_eq)]
          args=vm_call('vm_native_enum_args',vm_local(:self),vm_i32(index),[ *vm_local(:argv),vm_i32(8),vm_ins(:i32_add) ],[*vm_local(:argc),vm_i32(1),vm_ins(:i32_sub)])
          [*condition,Instruction.new(:if,bodies:[vm_result(args)],results:[])]
        end.flatten(1)
        if @enum_custom_descriptors
          symbol_guard=[*vm_load64(vm_local(:argv)),vm_i64(7),vm_ins(:i64_and),vm_i64(3),vm_ins(:i64_ne),Instruction.new(:if,bodies:[vm_error_return(type_error_class)],results:[])]
          enumerator_args=vm_call('vm_native_enum_args',vm_local(:self),[*vm_i32(0),*vm_call('vm_name',vm_load64(vm_local(:argv))),vm_ins(:i32_sub)], [*vm_local(:argv),vm_i32(8),vm_ins(:i32_add)], [*vm_local(:argc),vm_i32(1),vm_ins(:i32_sub)])
          default_args=vm_result(vm_call('vm_native_enum',vm_local(:self),vm_i32(0)))
          custom=[*vm_local(:argc),vm_ins(:i32_eqz),Instruction.new(:if,bodies:[default_args],results:[]),*symbol_guard,*cases,*vm_result(enumerator_args)]
          [*selector,Instruction.new(:if,bodies:[custom],results:[])]
        else
          [*kind,*selector,vm_ins(:i32_and),Instruction.new(:if,bodies:[[ *minimum,*cases ]],results:[])]
        end
      end

      def native_value_send_arms
        selectors={14=>%w[call [] to_proc arity parameters lambda?],15=>%w[dup clone each to_a entries next next_values peek peek_values rewind],17=>%w[lock unlock try_lock locked? owned?]}
        selectors.flat_map do |kind,names|
          condition=names.map { |name| [vm_local(:name),vm_i32(vm_selector(name)),vm_ins(:i32_eq)] }.reduce { |left,right| vm_or32(left,right) }
          arm_body=vm_call('vm_native_send',vm_local(:self),vm_local(:name),vm_local(:argv),vm_local(:argc),vm_local(:parent),vm_local(:block))
          vm_arm_dispatch=vm_and32(vm_kind_is(kind),condition)
          [*vm_arm_dispatch,Instruction.new(:if,bodies:[[*arm_body,vm_ins(:return)]],results:[])]
        end
      end

      def native_hash_send_arms
        %w[each each_pair each_key each_value keys values to_proc [] []=].flat_map do |name|
          body=vm_call('vm_native_hash_send',vm_local(:self),vm_local(:name),vm_local(:argv),vm_local(:argc),vm_local(:parent),vm_local(:block))
          vm_kind_selector_arm(3,name,[*body,vm_ins(:return)])
        end
      end
    end
  end
end
