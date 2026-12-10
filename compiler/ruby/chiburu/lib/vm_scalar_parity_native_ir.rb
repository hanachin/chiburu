# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  # Typed scalar builtin arms. This is an analysis companion and does not
  # parse/retain WAT; each arm is an explicit folded instruction tree.
  module VmScalarParityNativeIR
    BINARY_NUMERIC_OPS = {
      '+' => 0, '-' => 1, '*' => 2, '/' => 3, '%' => 4, 'modulo' => 4,
      '<' => 5, '<=' => 6, '>' => 7, '>=' => 8, '<=>' => 9,
      '===' => 10, 'eql?' => 11, '**' => 12
    }.freeze
    UNARY_NUMERIC_OPS = {
      'abs' => 0, 'magnitude' => 0, '-@' => 1, '+@' => 2,
      'to_i' => 3, 'to_int' => 3, 'to_f' => 4,
      'finite?' => 5, 'infinite?' => 6, 'nan?' => 7
    }.freeze
    INTEGER_BIT_OPS = {'&' => 0, '|' => 1, '^' => 2, '<<' => 3, '>>' => 4}.freeze
    ROUND_NUMERIC_OPS = {'floor'=>0, 'ceil'=>1, 'truncate'=>2, 'round'=>3}.freeze
    LEGACY_SELECTOR_ORDER = %w[
      __update_hash == + - * / % modulo < <= > >= <=> === eql? ** abs magnitude -@ +@ to_i to_int to_f
      finite? infinite? nan? floor ceil truncate round [] & | ^ << >> chr ~ to_s sqrt != kind_of? eql? ===
      __vm_float_decimal __vm_base64_encode_lines __vm_base64_encode __vm_base64_decode_text
      __vm_base64_decode_end __vm_pack_integer __vm_unpack_integer __vm_pack_float __vm_unpack_float
      __string_float __string_intern to_sym intern to_sym intern __symbol_text __range_initialize new
      __all_symbols inspect == eql? === <=> to_proc arity lambda? parameters call []
    ].freeze

    def builtins_ir
      base = super
      additions = []
      additions << scalar_arm_ir('==', [
        {'op'=>'if','arguments'=>[],'children'=>[call_ir('vm_is_numeric',[load_ir(:i64_load,'argv')])],
          'bodies'=>[[return_ir([call_ir('vm_numeric_binary',[const_ir(:i32,10),local_ir('self'),load_ir(:i64_load,'argv')])])]],'results'=>[]},
        {'op'=>'local_set','arguments'=>['p'],'children'=>[call_ir('alloc',[const_ir(:i32,8)])],'bodies'=>[],'results'=>[]},
        {'op'=>'i64_store','arguments'=>[0,8],'children'=>[local_ir('p'),local_ir('self')],'bodies'=>[],'results'=>[]},
        return_ir([call_ir('vm_send',[load_ir(:i64_load,'argv'),const_ir(:i32,scalar_symbol_id('==')),local_ir('p'),const_ir(:i32,1),local_ir('parent'),const_ir(:i64,0)])])
      ], condition:numeric_ir, arity:1)
      BINARY_NUMERIC_OPS.each do |name, op|
        additions << scalar_arm_ir(name,
          [return_ir([call_ir('vm_numeric_binary', [const_ir(:i32, op), local_ir('self'), load_ir(:i64_load, 'argv')])])],
          condition: numeric_ir, arity: 1)
      end
      UNARY_NUMERIC_OPS.each do |name, op|
        additions << scalar_arm_ir(name,
          [return_ir([call_ir('vm_numeric_unary', [const_ir(:i32, op), local_ir('self')])])],
          condition: numeric_ir)
      end
      ROUND_NUMERIC_OPS.each do |name, op|
        optional = {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_gt_u',[],[local_ir('argc'),const_ir(:i32,1)])],
          'bodies'=>[[return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,argument_error_class)]),const_ir(:i64,0)])]],'results'=>[]}
        optional_digits = {'op'=>'if','arguments'=>[],'children'=>[local_ir('argc')],
          'bodies'=>[[load_ir(:i64_load,'argv')],[const_ir(:i64,1)]],'results'=>['i64']}
        additions << scalar_arm_ir(name,[optional,return_ir([call_ir('vm_numeric_round',[const_ir(:i32,op),local_ir('self'),optional_digits])])],condition:numeric_ir,arity:nil)
      end
      additions << scalar_arm_ir('[]',integer_index_body,condition:integer_ir,arity:1)
      INTEGER_BIT_OPS.each do |name, op|
        additions << scalar_arm_ir(name,
          [return_ir([call_ir('vm_integer_bits', [const_ir(:i32, op), local_ir('self'), load_ir(:i64_load, 'argv')])])],
          condition: integer_ir, arity: 1)
      end
      additions << scalar_arm_ir('!=', [
        call_ir('vm_send',[local_ir('self'),const_ir(:i32,scalar_symbol_id('==')),local_ir('argv'),const_ir(:i32,1),local_ir('parent'),const_ir(:i64,0)]),
        {'op'=>'local_set','arguments'=>['t'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_set','arguments'=>['v'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_set','arguments'=>['s'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'if','arguments'=>[],'children'=>[local_ir('s')],'bodies'=>[[return_ir([local_ir('s'),local_ir('v'),local_ir('t')])]],'results'=>[]},
        return_ir([const_ir(:i32,0),op_ir('select',[],[const_ir(:i64,6),const_ir(:i64,2),call_ir('false_value',[local_ir('v')])]),const_ir(:i64,0)])
      ],arity:1)
      additions << scalar_arm_ir('kind_of?', [scalar_result_ir(op_ir('select',[],[const_ir(:i64,6),const_ir(:i64,2),call_ir('vm_is_a',[local_ir('self'),load_ir(:i64_load,'argv')])]))],arity:1)
      sqrt_body=[
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i64_ne',[],[op_ir('i64_and',[],[load_ir(:i64_load,'argv'),const_ir(:i64,7)]),const_ir(:i64,1)])],
          'bodies'=>[[return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,type_error_class)]),const_ir(:i64,0)])]],'results'=>[]},
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i64_lt_s',[],[load_ir(:i64_load,'argv'),const_ir(:i64,1)])],
          'bodies'=>[[return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,argument_error_class)]),const_ir(:i64,0)])]],'results'=>[]},
        scalar_result_ir(call_ir('vm_integer_sqrt',[load_ir(:i64_load,'argv')]))
      ]
      additions << scalar_arm_ir('sqrt', sqrt_body,
        condition: op_ir('i32_and',[],[op_ir('i32_eq',[],[local_ir('kind'),const_ir(:i32,11)]),op_ir('i32_eq',[],[load_ir(:i32_load,'p',32),const_ir(:i32,scalar_class_id('Integer'))])]),arity:1)
      additions << scalar_arm_ir('~',[scalar_result_ir(op_ir('i64_or',[],[op_ir('i64_shl',[],[op_ir('i64_xor',[],[op_ir('i64_shr_s',[],[local_ir('self'),const_ir(:i64,3)]),const_ir(:i64,-1)]),const_ir(:i64,3)]),const_ir(:i64,1)]))],condition:integer_ir)
      additions << scalar_arm_ir('to_s',[
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_gt_u',[],[local_ir('argc'),const_ir(:i32,1)])],
          'bodies'=>[[return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,argument_error_class)]),const_ir(:i64,0)])]],'results'=>[]},
        return_ir([call_ir('vm_integer_base_text',[local_ir('self'),{'op'=>'if','arguments'=>[],'children'=>[local_ir('argc')],'bodies'=>[[load_ir(:i64_load,'argv')],[const_ir(:i64,81)]],'results'=>['i64']}])])
      ],condition:integer_ir,arity:nil)
      { '__vm_float_decimal'=>['vm_float_decimal',numeric_ir,2], '__vm_base64_encode_lines'=>['vm_base64_encode_lines',string_ir,1],
        '__vm_base64_encode'=>['vm_base64_encode',string_ir,0], '__string_float'=>['vm_string_float',string_ir,0],
        '__symbol_text'=>['vm_symbol_text',symbol_ir,0] }.each do |selector,(target,condition,arity)|
        arguments = case target
          when 'vm_float_decimal' then [op_ir('i64_reinterpret_f64',[],[call_ir('vm_number',[local_ir('self')])]),op_ir('i32_wrap_i64',[],[op_ir('i64_shr_s',[],[load_ir(:i64_load,'argv'),const_ir(:i64,3)])]),op_ir('i32_wrap_i64',[],[op_ir('i64_shr_s',[],[load_ir(:i64_load,'argv',8),const_ir(:i64,3)])])]
          when 'vm_base64_encode_lines' then [local_ir('self'),load_ir(:i64_load,'argv')]
          when 'vm_base64_encode','vm_string_float' then [local_ir('self')]
          when 'vm_string_intern' then [local_ir('self')]
          else [local_ir('self')]
        end
        value=call_ir(target,arguments)
        body=target=='vm_base64_encode_lines' ? [return_ir([value])] : [scalar_result_ir(value)]
        additions << scalar_arm_ir(selector,body,condition:condition,arity:arity)
      end
      %w[__vm_base64_decode_text __vm_base64_decode_end].each_with_index do |selector,mode|
        additions << scalar_arm_ir(selector,[return_ir([call_ir('vm_base64_decode',[local_ir('self'),load_ir(:i64_load,'argv'),const_ir(:i32,mode)])])],condition:string_ir,arity:1)
      end
      additions << scalar_arm_ir('__vm_pack_integer',[return_ir([call_ir('vm_pack_integer',[local_ir('self'),load_ir(:i64_load,'argv'),load_ir(:i64_load,'argv',8)])])],condition:integer_ir,arity:2)
      additions << scalar_arm_ir('__vm_unpack_integer',[return_ir([call_ir('vm_unpack_integer',[local_ir('self'),load_ir(:i64_load,'argv'),load_ir(:i64_load,'argv',8),load_ir(:i64_load,'argv',16),load_ir(:i64_load,'argv',24)])])],condition:string_ir,arity:4)
      additions << scalar_arm_ir('__vm_pack_float',[return_ir([call_ir('vm_pack_float',[local_ir('self'),load_ir(:i64_load,'argv'),load_ir(:i64_load,'argv',8)])])],condition:numeric_ir,arity:2)
      additions << scalar_arm_ir('__vm_unpack_float',[return_ir([call_ir('vm_unpack_float',[local_ir('self'),load_ir(:i64_load,'argv'),load_ir(:i64_load,'argv',8)])])],condition:string_ir,arity:2)
      additions << scalar_arm_ir('__all_symbols',[scalar_result_ir(call_ir('vm_all_symbols',[]))])
      %w[eql? ===].each do |selector|
        additions << scalar_arm_ir(selector,[scalar_result_ir(call_ir('value_eq',[local_ir('self'),load_ir(:i64_load,'argv')]))],condition:string_ir,arity:1)
        additions << scalar_arm_ir(selector,[scalar_result_ir(op_ir('select',[],[const_ir(:i64,6),const_ir(:i64,2),op_ir('i64_eq',[],[local_ir('self'),load_ir(:i64_load,'argv')])]))],condition:symbol_ir,arity:1)
      end
      additions << scalar_arm_ir('==',[scalar_result_ir(op_ir('select',[],[const_ir(:i64,6),const_ir(:i64,2),op_ir('i64_eq',[],[local_ir('self'),load_ir(:i64_load,'argv')])]))],condition:symbol_ir,arity:1)
      symbol_compare_body=[
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i64_ne',[],[op_ir('i64_and',[],[load_ir(:i64_load,'argv'),const_ir(:i64,7)]),const_ir(:i64,3)])],
          'bodies'=>[[scalar_result_ir(const_ir(:i64,0))]],'results'=>[]},
        scalar_result_ir(call_ir('vm_scalar_compare',[call_ir('vm_symbol_text',[local_ir('self')]),call_ir('vm_symbol_text',[load_ir(:i64_load,'argv')])]))
      ]
      additions << scalar_arm_ir('<=>',symbol_compare_body,condition:symbol_ir,arity:1)
      %w[__string_intern to_sym intern].each do |selector|
        additions << scalar_arm_ir(selector,[scalar_result_ir(call_ir('vm_string_intern',[local_ir('self')]))],condition:string_ir)
      end
      additions << scalar_arm_ir('to_sym',[scalar_result_ir(local_ir('self'))],condition:symbol_ir)
      additions << scalar_arm_ir('intern',[scalar_result_ir(local_ir('self'))],condition:symbol_ir)
      additions << scalar_arm_ir('to_proc',[
        {'op'=>'local_set','arguments'=>['v'],'children'=>[call_ir('vm_native_proc',[local_ir('self')])],'bodies'=>[],'results'=>[]},
        {'op'=>'i32_store','arguments'=>[40,4],'children'=>[op_ir('i32_wrap_i64',[],[local_ir('v')]),const_ir(:i32,2)],'bodies'=>[],'results'=>[]},
        scalar_result_ir(local_ir('v'))
      ],condition:symbol_ir)
      symbol_proc=op_ir('i32_and',[],[op_ir('i32_eq',[],[local_ir('kind'),const_ir(:i32,14)]),op_ir('i32_eq',[],[load_ir(:i32_load,'p',40),const_ir(:i32,2)])])
      additions << scalar_arm_ir('arity',[scalar_result_ir(const_ir(:i64,-15))],condition:symbol_proc)
      additions << scalar_arm_ir('lambda?',[scalar_result_ir(const_ir(:i64,6))],condition:symbol_proc)
      colon=blob(':'.b)
      dynamic_entry=call_ir('vm_dynamic_symbol_entry',[op_ir('i32_wrap_i64',[],[op_ir('i64_shr_u',[],[local_ir('self'),const_ir(:i64,3)])])])
      dynamic_inspect=scalar_result_ir(call_ir('vm_text_concat',[call_ir('string_copy',[const_ir(:i32,colon),const_ir(:i32,1)]),call_ir('vm_symbol_text_mode',[local_ir('self'),const_ir(:i32,1)])]))
      additions << scalar_arm_ir('inspect',[{'op'=>'if','arguments'=>[],'children'=>[dynamic_entry],'bodies'=>[[dynamic_inspect]],'results'=>[]}],condition:symbol_ir)
      update_error=->(klass) { return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,klass)]),const_ir(:i64,0)]) }
      update_types=[0,8,16].map do |offset|
        value=load_ir(:i64_load,'argv',offset)
        op_ir('i64_ne',[],[op_ir('i64_and',[],[value,const_ir(:i64,7)]),const_ir(:i64,1)])
      end
      update_bad=op_ir('i32_or',[],[update_types[0],op_ir('i32_or',[],[update_types[1],update_types[2]])])
      update_value=op_ir('i64_xor',[],[local_ir('t'),
        op_ir('i64_extend_i32_s',[],[op_ir('i32_shl',[],[op_ir('i32_wrap_i64',[],[op_ir('i64_shr_s',[],[load_ir(:i64_load,'argv',16),const_ir(:i64,3)])]),
          op_ir('i32_and',[],[op_ir('i32_wrap_i64',[],[local_ir('v')]),const_ir(:i32,15)])])])])
      additions << scalar_arm_ir('__update_hash',[
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_ne',[],[local_ir('argc'),const_ir(:i32,3)])],'bodies'=>[[update_error.call(argument_error_class)]],'results'=>[]},
        {'op'=>'if','arguments'=>[],'children'=>[update_bad],'bodies'=>[[update_error.call(type_error_class)]],'results'=>[]},
        {'op'=>'local_set','arguments'=>['t'],'children'=>[op_ir('i64_shr_s',[],[load_ir(:i64_load,'argv'),const_ir(:i64,3)])],'bodies'=>[],'results'=>[]},
        {'op'=>'local_set','arguments'=>['v'],'children'=>[op_ir('i64_shr_s',[],[load_ir(:i64_load,'argv',8),const_ir(:i64,3)])],'bodies'=>[],'results'=>[]},
        scalar_result_ir(call_ir('vm_tag_int',[update_value]))
      ],arity:nil)
      range_initialize=[
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_and',[],[load_ir(:i32_load,'p',4),const_ir(:i32,1)])],'bodies'=>[[update_error.call(frozen_error_class)]],'results'=>[]},
        {'op'=>'if','arguments'=>[],'children'=>[load_ir(:i32_load,'p',52)],'bodies'=>[[update_error.call(scalar_class_id('NameError'))]],'results'=>[]},
        {'op'=>'i64_store','arguments'=>[32,8],'children'=>[local_ir('p'),load_ir(:i64_load,'argv')],'bodies'=>[],'results'=>[]},
        {'op'=>'i64_store','arguments'=>[40,8],'children'=>[local_ir('p'),load_ir(:i64_load,'argv',8)],'bodies'=>[],'results'=>[]},
        {'op'=>'i32_store','arguments'=>[48,4],'children'=>[local_ir('p'),op_ir('i32_eqz',[],[call_ir('false_value',[load_ir(:i64_load,'argv',16)])])],'bodies'=>[],'results'=>[]},
        {'op'=>'i32_store','arguments'=>[52,4],'children'=>[local_ir('p'),const_ir(:i32,1)],'bodies'=>[],'results'=>[]},
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_eq',[],[load_ir(:i32_load,'p',8),const_ir(:i32,scalar_class_id('Range'))])],
          'bodies'=>[[{'op'=>'i32_store','arguments'=>[4,4],'children'=>[local_ir('p'),const_ir(:i32,1)],'bodies'=>[],'results'=>[]}]],'results'=>[]},
        scalar_result_ir(local_ir('self'))
      ]
      additions << scalar_arm_ir('__range_initialize',range_initialize,condition:op_ir('i32_eq',[],[local_ir('kind'),const_ir(:i32,13)]),arity:3)
      range_new_condition=op_ir('i32_and',[],[op_ir('i32_eq',[],[local_ir('kind'),const_ir(:i32,11)]),call_ir('vm_object_class_has_base',[load_ir(:i32_load,'p',32),const_ir(:i32,scalar_class_id('Range'))])])
      range_new=[
        {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_or',[],[op_ir('i32_lt_u',[],[local_ir('argc'),const_ir(:i32,2)]),op_ir('i32_gt_u',[],[local_ir('argc'),const_ir(:i32,3)])])],'bodies'=>[[update_error.call(argument_error_class)]],'results'=>[]},
        {'op'=>'local_set','arguments'=>['v'],'children'=>[op_ir('i64_extend_i32_u',[],[call_ir('alloc',[const_ir(:i32,56)])])],'bodies'=>[],'results'=>[]},
        call_ir('init_header',[op_ir('i32_wrap_i64',[],[local_ir('v')]),const_ir(:i32,13),const_ir(:i32,24)]),
        {'op'=>'i32_store','arguments'=>[8,4],'children'=>[op_ir('i32_wrap_i64',[],[local_ir('v')]),load_ir(:i32_load,'p',32)],'bodies'=>[],'results'=>[]},
        {'op'=>'i64_store','arguments'=>[32,8],'children'=>[op_ir('i32_wrap_i64',[],[local_ir('v')]),load_ir(:i64_load,'argv')],'bodies'=>[],'results'=>[]},
        {'op'=>'i64_store','arguments'=>[40,8],'children'=>[op_ir('i32_wrap_i64',[],[local_ir('v')]),load_ir(:i64_load,'argv',8)],'bodies'=>[],'results'=>[]},
        {'op'=>'i32_store','arguments'=>[48,4],'children'=>[op_ir('i32_wrap_i64',[],[local_ir('v')]),{'op'=>'if','arguments'=>[],'children'=>[local_ir('argc')],'bodies'=>[[op_ir('i32_eqz',[],[call_ir('false_value',[load_ir(:i64_load,'argv',16)])])],[const_ir(:i32,0)]],'results'=>['i32']}],'bodies'=>[],'results'=>[]},
        {'op'=>'i32_store','arguments'=>[52,4],'children'=>[op_ir('i32_wrap_i64',[],[local_ir('v')]),const_ir(:i32,1)],'bodies'=>[],'results'=>[]},
        scalar_result_ir(local_ir('v'))
      ]
      additions << scalar_arm_ir('new',range_new,condition:range_new_condition,arity:nil)
      symbol_proc_closure=op_ir('i32_and',[],[op_ir('i32_eq',[],[local_ir('kind'),const_ir(:i32,14)]),op_ir('i32_and',[],[
        op_ir('i32_eq',[],[load_ir(:i32_load,'p',40),const_ir(:i32,2)]),
        op_ir('i64_eq',[],[op_ir('i64_and',[],[load_ir(:i64_load,'p',32),const_ir(:i64,7)]),const_ir(:i64,3)])])])
      %w[call []].each do |selector|
        reflective=[
          {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_lt_u',[],[local_ir('argc'),const_ir(:i32,1)])],'bodies'=>[[update_error.call(argument_error_class)]],'results'=>[]},
          return_ir([call_ir('vm_send',[load_ir(:i64_load,'argv'),call_ir('vm_name',[load_ir(:i64_load,'p',32)]),op_ir('i32_add',[],[local_ir('argv'),const_ir(:i32,8)]),op_ir('i32_sub',[],[local_ir('argc'),const_ir(:i32,1)]),local_ir('parent'),local_ir('block')])])
        ]
        additions << scalar_arm_ir(selector,reflective,condition:symbol_proc_closure,arity:nil)
      end
      parameter_pair=->(kind,offset) do
        [
          {'op'=>'local_set','arguments'=>['v'],'children'=>[call_ir('new_array',[const_ir(:i32,1)])],'bodies'=>[],'results'=>[]},
          {'op'=>'i64_store','arguments'=>[0,8],'children'=>[call_ir('vm_array_data',[local_ir('v')]),const_ir(:i64,(scalar_symbol_id(kind)<<3)|3)],'bodies'=>[],'results'=>[]},
          {'op'=>'i64_store','arguments'=>[0,8],'children'=>[op_ir('i32_add',[],[call_ir('vm_array_data',[local_ir('t')]),const_ir(:i32,offset)]),local_ir('v')],'bodies'=>[],'results'=>[]}
        ]
      end
      additions << scalar_arm_ir('parameters',[
        {'op'=>'local_set','arguments'=>['t'],'children'=>[call_ir('new_array',[const_ir(:i32,2)])],'bodies'=>[],'results'=>[]},
        *parameter_pair.call('req',0),*parameter_pair.call('rest',8),scalar_result_ir(local_ir('t'))
      ],condition:symbol_proc)
      additions << scalar_arm_ir('chr',integer_chr_body,condition:integer_ir,arity:nil)
      ordered=[]
      LEGACY_SELECTOR_ORDER.each do |selector|
        index=additions.index { |node| node && scalar_selector_name_ir(node)==selector }
        ordered << additions.delete_at(index) if index
      end
      extras=additions.compact
      raise ModuleIR::Invalid,"unexpected typed scalar selectors: #{extras.map{|node|scalar_selector_name_ir(node)}.join(',')}" unless extras.empty?
      ordered + base
    end

    private

    def scalar_arm_ir(name, body, condition: nil, arity: 0)
      return nil if @trim && !@dynamic_names && !@required_builtins.include?(name)
      test = op_ir('i32_eq', [], [local_ir('name'), const_ir(:i32, scalar_symbol_id(name))])
      test = op_ir('i32_and', [], [condition, test]) if condition
      arm = []
      if arity
        arm << {'op'=>'if', 'arguments'=>[], 'children'=>[
          op_ir('i32_ne', [], [local_ir('argc'), const_ir(:i32, arity)])
        ], 'bodies'=>[[return_ir([const_ir(:i32, 1), call_ir('vm_error', [const_ir(:i32, argument_error_class)]), const_ir(:i64, 0)])]], 'results'=>[]}
      end
      arm.concat(body)
      {'op'=>'if', 'arguments'=>[], 'children'=>[test], 'bodies'=>[arm], 'results'=>[]}
    end

    def scalar_symbol_id(name) = @symbol_ids.fetch(name) { @symbol_ids[name] }

    def scalar_selector_name_ir(node)
      pending=[node.fetch('children',[]).first]
      until pending.empty?
        current=pending.pop
        next unless current.is_a?(Hash)
        if current['op']=='i32_eq' && current.dig('children',0,'op')=='local_get' && current.dig('children',0,'arguments')==['name']
          return @symbol_ids.key(current.dig('children',1,'arguments',0))
        end
        pending.concat(current.fetch('children',[]))
      end
      nil
    end

    def numeric_ir
      call_ir('vm_is_numeric', [local_ir('self')])
    end

    def string_ir = op_ir('i32_eq',[],[local_ir('kind'),const_ir(:i32,1)])
    def symbol_ir = op_ir('i64_eq',[],[op_ir('i64_and',[],[local_ir('self'),const_ir(:i64,7)]),const_ir(:i64,3)])
    def scalar_class_id(name) = @snapshot&.dig('classes',name,'id') || 0
    def scalar_result_ir(value) = return_ir([const_ir(:i32,0),value,const_ir(:i64,0)])

    def integer_index_body
      error = ->(klass) { return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,klass)]),const_ir(:i64,0)]) }
      is_integer = ->(value) { op_ir('i64_eq',[],[op_ir('i64_and',[],[value,const_ir(:i64,7)]),const_ir(:i64,1)]) }
      as_integer = ->(value) { op_ir('i64_shr_s',[],[value,const_ir(:i64,3)]) }
      set = ->(name,value) { {'op'=>'local_set','arguments'=>[name],'children'=>[value],'bodies'=>[],'results'=>[]} }
      branch = ->(condition,body) { {'op'=>'if','arguments'=>[],'children'=>[condition],'bodies'=>[body],'results'=>[]} }
      tagged = ->(value) { scalar_result_ir(call_ir('vm_tag_int',[value])) }
      arg=load_ir(:i64_load,'argv')
      body=[]
      convert_argument=[
        call_ir('vm_send',[arg,const_ir(:i32,scalar_symbol_id('__to_int')),const_ir(:i32,0),const_ir(:i32,0),local_ir('parent'),const_ir(:i64,0)]),
        {'op'=>'local_set','arguments'=>['t'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_set','arguments'=>['v'],'children'=>[],'bodies'=>[],'results'=>[]},
        {'op'=>'local_set','arguments'=>['s'],'children'=>[],'bodies'=>[],'results'=>[]},
        branch.call(local_ir('s'),[return_ir([local_ir('s'),local_ir('v'),local_ir('t')])]),
        branch.call(op_ir('i64_ne',[],[op_ir('i64_and',[],[local_ir('v'),const_ir(:i64,7)]),const_ir(:i64,1)]),[error.call(type_error_class)]),
        set.call('t',as_integer.call(local_ir('v')))
      ]
      body << {'op'=>'if','arguments'=>[],'children'=>[op_ir('i64_ne',[],[op_ir('i64_and',[],[arg,const_ir(:i64,7)]),const_ir(:i64,1)])],
        'bodies'=>[convert_argument,[set.call('t',as_integer.call(arg))]],'results'=>[]}
      body << branch.call(op_ir('i64_lt_s',[],[local_ir('t'),const_ir(:i64,0)]),[scalar_result_ir(const_ir(:i64,1))])
      negative = op_ir('i64_lt_s',[],[as_integer.call(local_ir('self')),const_ir(:i64,0)])
      body << branch.call(op_ir('i64_ge_s',[],[local_ir('t'),const_ir(:i64,61)]),[tagged.call(op_ir('i64_extend_i32_u',[],[negative]))])
      shifted = op_ir('i64_shr_s',[],[as_integer.call(local_ir('self')),local_ir('t')])
      body << tagged.call(op_ir('i64_and',[],[shifted,const_ir(:i64,1)]))
      body
    end

    def integer_chr_body
      error=->(klass){return_ir([const_ir(:i32,1),call_ir('vm_error',[const_ir(:i32,klass)]),const_ir(:i64,0)])}
      set=->(name,value){ {'op'=>'local_set','arguments'=>[name],'children'=>[value],'bodies'=>[],'results'=>[]} }
      branch=->(condition,body){ {'op'=>'if','arguments'=>[],'children'=>[condition],'bodies'=>[body],'results'=>[]} }
      cmp=->(op,value){op_ir(op,[],[local_ir('self'),const_ir(:i64,value)])}
      range_error=scalar_class_id('RangeError')
      noarg=[
        branch.call(op_ir('i32_or',[],[cmp.call('i64_lt_s',1),cmp.call('i64_gt_s',2041)]),[error.call(range_error)]),
        set.call('v',call_ir('vm_string_chr',[local_ir('self')])),
        branch.call(cmp.call('i64_ge_s',1025),
          [set.call('v',call_ir('vm_string_force_encoding',[local_ir('v'),const_ir(:i64,6)]))]),
        scalar_result_ir(local_ir('v'))
      ]
      # The default encoding branch is explicit to preserve the original else path.
      noarg[2]={'op'=>'if','arguments'=>[],'children'=>[cmp.call('i64_ge_s',1025)],
        'bodies'=>[[set.call('v',call_ir('vm_string_force_encoding',[local_ir('v'),const_ir(:i64,6)]))],
          [set.call('v',call_ir('vm_string_force_encoding',[local_ir('v'),const_ir(:i64,17)]))]],'results'=>[]}
      utf8_error=op_ir('i32_or',[],[cmp.call('i64_lt_s',1),op_ir('i32_or',[],[cmp.call('i64_gt_s',8912889),
        op_ir('i32_and',[],[op_ir('i64_ge_s',[],[local_ir('self'),const_ir(:i64,442369)]),op_ir('i64_le_s',[],[local_ir('self'),const_ir(:i64,458745)])])])])
      encoded=[
        set.call('s',call_ir('vm_integer_chr_encoding',[load_ir(:i64_load,'argv')])),
        branch.call(op_ir('i32_eq',[],[local_ir('s'),const_ir(:i32,0)]),[error.call(type_error_class)]),
        branch.call(op_ir('i32_lt_s',[],[local_ir('s'),const_ir(:i32,0)]),[error.call(argument_error_class)]),
        branch.call(op_ir('i32_eq',[],[local_ir('s'),const_ir(:i32,3)]),[
          branch.call(op_ir('i32_or',[],[cmp.call('i64_lt_s',1),cmp.call('i64_gt_s',1017)]),[error.call(range_error)]),
          scalar_result_ir(call_ir('vm_string_force_encoding',[call_ir('vm_string_chr',[local_ir('self')]),const_ir(:i64,17)]))
        ]),
        branch.call(op_ir('i32_eq',[],[local_ir('s'),const_ir(:i32,2)]),[
          branch.call(op_ir('i32_or',[],[cmp.call('i64_lt_s',1),cmp.call('i64_gt_s',2041)]),[error.call(range_error)]),
          scalar_result_ir(call_ir('vm_string_force_encoding',[call_ir('vm_string_chr',[local_ir('self')]),const_ir(:i64,6)]))
        ]),
        branch.call(utf8_error,[error.call(range_error)]),
        scalar_result_ir(call_ir('vm_string_utf8_chr',[local_ir('self')]))
      ]
      [branch.call(op_ir('i32_gt_u',[],[local_ir('argc'),const_ir(:i32,1)]),[error.call(argument_error_class)]),
       {'op'=>'if','arguments'=>[],'children'=>[op_ir('i32_eqz',[],[local_ir('argc')])],'bodies'=>[noarg],'results'=>[]},
       *encoded]
    end

    def integer_ir
      op_ir('i64_eq', [], [op_ir('i64_and', [], [local_ir('self'), const_ir(:i64, 7)]), const_ir(:i64, 1)])
    end

    def local_ir(name) = {'op'=>'local_get', 'arguments'=>[name.to_s], 'children'=>[], 'bodies'=>[], 'results'=>[]}
    def const_ir(type, value) = {'op'=>"#{type}_const", 'arguments'=>[value], 'children'=>[], 'bodies'=>[], 'results'=>[]}
    def call_ir(name, children) = {'op'=>'call', 'arguments'=>[name], 'children'=>children, 'bodies'=>[], 'results'=>[]}
    def op_ir(name, arguments=[], children=[]) = {'op'=>name.to_s, 'arguments'=>arguments, 'children'=>children, 'bodies'=>[], 'results'=>[]}
    def return_ir(children) = {'op'=>'return', 'arguments'=>[], 'children'=>children, 'bodies'=>[], 'results'=>[]}
    def load_ir(op, local, offset=0)
      {'op'=>op.to_s, 'arguments'=>[offset, (op.to_s.start_with?('i64') ? 8 : 4)],
       'children'=>[local_ir(local)], 'bodies'=>[], 'results'=>[]}
    end
  end
end
