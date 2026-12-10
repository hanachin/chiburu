# frozen_string_literal: true
require_relative 'symbol_labels'; require_relative 'completion_data_index'; require_relative 'native_collection_runtime_ir'
require_relative 'native_static_runtime_ir'; module ChiburuPrototype
  module ArrayCompletionRuntime
    def to_a_symbol = @symbol_ids.fetch('to_a')
    def utf8_inspect_ranges
      @utf8_inspect_ranges ||= JSON.parse(File.read(File.join(__dir__,'utf8_inspect_ranges.json'))).fetch('ranges')
    end
    def utf8_inspect_range_count = utf8_inspect_ranges.size
    def utf8_inspect_range_table
      at=blob(utf8_inspect_ranges.flatten.pack('V*'))
      (@completion_text_addresses ||= [])<<at
      at
    end
    def quote_escapes
      {7=>97,8=>98,9=>116,10=>110,11=>118,12=>102,13=>114,27=>101,34=>34,92=>92}.map{|x,y|"(if (i32.eq (local.get $x) (i32.const #{x})) (then (local.set $esc (i32.const #{y}))))"}.join
    end
    def symbol_inspect_text
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        symbols=@runtime_symbol_ids || @symbol_ids
        count=(symbols.values.max || -1)+1
        rows=Array.new(count){[0,0]}
        symbols.each do |name,id|
          text=name.to_sym.inspect.b
          rows[id]=[blob(text),text.bytesize]
        end
        table=blob(rows.flatten.pack('V*'))
        return <<~WAT
          (if (i32.and
            (i64.eq (i64.and (local.get $v) (i64.const 7)) (i64.const 3))
            (i64.lt_u (i64.shr_u (local.get $v) (i64.const 3)) (i64.const #{count}))) (then
            (local.set $p (i32.add (i32.const #{table}) (i32.mul (i32.wrap_i64 (i64.shr_u (local.get $v) (i64.const 3))) (i32.const 8))))
            (if (i32.load (local.get $p)) (then
              (return (i32.const 0) (call $vm_text (i32.load (local.get $p)) (i32.load offset=4 (local.get $p))) (i64.const 0))))))
        WAT
      end
      (@runtime_symbol_ids || @symbol_ids).map do |name,id|
        text=name.to_sym.inspect; at=blob(text.b)
        "(if (i64.eq (local.get $v) (i64.const #{(id<<3)|3})) (then (return (i32.const 0) (call $vm_text (i32.const #{at}) (i32.const #{text.bytesize})) (i64.const 0))))"
      end.join
    end
    def symbol_hash_label_exceptions
      @symbol_ids.filter_map do |name,id|
        label=SymbolLabels.text(name)
        # ASCII-only Symbols use \xHH for controls; UTF-8 Strings use \uHHHH.
        next if label==name || label==name.dup.force_encoding(Encoding::UTF_8).inspect
        at=blob(label.b)
        (@completion_text_addresses ||= [])<<at
        "(if (i64.eq (local.get $v) (i64.const #{(id<<3)|3})) (then (return (call $vm_text (i32.const #{at}) (i32.const #{label.bytesize})))))"
      end.join
    end
    def inspect_symbol = @symbol_ids.fetch('inspect')
    def to_s_symbol = @symbol_ids.fetch('to_s')
    def eql_symbol = @symbol_ids.fetch('eql?')
    def hash_symbol = @symbol_ids.fetch('hash')
    def hash_to_int_symbol = @symbol_ids.fetch('__to_int')
    def float_index
      return '' unless @active_ireps.any?{|r|r['pool'].any?{|p|p.key?('float_bits')}}
      '(if (i32.eq (call $vm_kind (local.get $v)) (i32.const 12)) (then (return (i64.trunc_sat_f64_s (f64.load offset=32 (i32.wrap_i64 (local.get $v)))))))'
    end
    def float_text_needed? = @snapshot['classes'].key?('Float')
    def float_text_runtime_wat = float_text_needed? ? '{{native_float_text_fields}}' : ''
    def scalar_float_text = float_text_needed? ? '(if (i32.eq (call $vm_kind (local.get $v)) (i32.const 12)) (then (return (call $vm_float_bits_text (i64.load offset=32 (i32.wrap_i64 (local.get $v)))))))' : ''
    {'zero'=>'0.0','negative_zero'=>'-0.0','infinity'=>'Infinity','negative_infinity'=>'-Infinity','nan'=>'NaN'}.each do |name,text|
      define_method('float_'+name+'_text'){ at=blob(text.b); "(call $vm_text (i32.const #{at}) (i32.const #{text.bytesize}))" }
    end
    # A selector can be specialized only when every retained call site proves
    # the same restriction. Reflection and missing facts retain the full arm.
    def native_sites(name)
      return nil unless @trim && !@dynamic_names
      sites=@reachability_manifest.dig('receiver_facts','sites')&.select{|s|s['method']==name}
      sites unless sites.nil? || sites.empty?
    end
    def scalar_receiver_only?(name)
      sites=native_sites(name)
      sites && sites.all?{|s|s['receiver_types'] && !s['receiver_types'].empty? && s['receiver_types'].all?{|f|f['kind']=='instance' && %w[Integer String].include?(f['class'])}}
    end
    def numeric_repeat_only?
      sites=native_sites('*')
      sites && sites.all?{|s|args=s.fetch('argument_types',{});a=args[1] || args['1'];a && !a.empty? && a.all?{|f|f['kind']=='instance' && %w[Integer Float].include?(f['class'])}}
    end
    def extended_indices?
      @active_ireps.any?{|r|r['pool'].any?{|p|p.key?('float_bits')} || r['instructions'].any?{|i|%w[RANGE_INC RANGE_EXC].include?(i['op'])}} || @snapshot['objects'].any?{|o|%w[Range Float].include?(o['class'])}
    end
    def generate
      wat=super
      if @module_assembly_ir
        completion_index=@module_assembly_completion_manifest
      else
        index=CompletionDataIndex.new
        wat=index.prune(wat,@completion_text_addresses.to_a)
        completion_index=index.manifest
      end
      @manifest['emission_ir']=@emission_ir.summary.merge('completion_index'=>completion_index, 'backend'=>'native_ir')
      # Body deletion is authorized separately by the current native audit.
      wat
    end

    def float_class = cid('Float')
    def range_class = cid('Range')
    def symbol_class = cid('Symbol')
    def range_error_class = cid('RangeError')
    def globals_table
      @globals_table ||= blob("\0"*((@symbol_ids.values.max+1)*8))
    end
    def runtime_template
      @native_generic_array=true; template=super
      # Entry/rest handling is bound by VmExecutionNativeIR.
      extra='{{native_collection_runtime_fields}}'










      float_text=float_text_runtime_wat
      hash=ModuleIR::AssemblyCatalog.capture_section { ModuleIR::NativeCollectionRuntimeIR.write_template('generic_hash_runtime',constants:{frozen_error_class:frozen_error_class,runtime_error_class:runtime_error_class},field_ids:%w[vm_hash_abi vm_hash_data vm_hash_get vm_hash_set vm_hash_set_at vm_hash_equal],string_data:true) }
      @runtime_main_plan.slot(:native_collection_runtime_fields)
      @runtime_main_plan.slot(:native_float_text_fields) unless float_text.empty?
      @runtime_main_plan.append_section(hash)
      return '' if @runtime_plan_only
      template+extra+float_text+hash
    end

    def builtins_ir
      base=super
      locals={0=>'self',1=>'name',2=>'argv',3=>'argc',4=>'parent',5=>'block',6=>'id',7=>'p',8=>'kind',9=>'init_value',10=>'v',11=>'s',12=>'t'}
      nodes=base.empty? || base.first.is_a?(Hash) ? base : ModuleIR::NativeInstructionTreeAdapter.sequence(base,locals:locals)
      nodes=collection_ir_rewrite_base_nodes(nodes)
      @emitted_builtins ||= []
      special=[]
      arms={
        '!'=>[collection_ir_return(collection_ir_c32(0),collection_ir_expr(:select,collection_ir_c64(6),collection_ir_c64(2),collection_ir_expr(:i32_or,collection_ir_expr(:i64_eqz,collection_ir_local('self')),collection_ir_expr(:i64_eq,collection_ir_local('self'),collection_ir_c64(2)))),collection_ir_c64(0))],
        '-@'=>[collection_ir_return(collection_ir_c32(0),collection_ir_expr(:i64_or,collection_ir_expr(:i64_shl,collection_ir_expr(:i64_sub,collection_ir_c64(0),collection_ir_expr(:i64_shr_s,collection_ir_local('self'),collection_ir_c64(3))),collection_ir_c64(3)),collection_ir_c64(1)),collection_ir_c64(0))],
        'begin'=>[collection_ir_kind_arm(13,[collection_ir_return(collection_ir_c32(0),collection_ir_load(:i64_load,'p',32),collection_ir_c64(0))])],
        'end'=>[collection_ir_kind_arm(13,[collection_ir_return(collection_ir_c32(0),collection_ir_load(:i64_load,'p',40),collection_ir_c64(0))])],
        'exclude_end?'=>[collection_ir_kind_arm(13,[collection_ir_return(collection_ir_c32(0),collection_ir_expr(:select,collection_ir_c64(6),collection_ir_c64(2),collection_ir_load(:i32_load,'p',48)),collection_ir_c64(0))])],
        'to_int'=>[collection_ir_if(collection_ir_expr(:i64_eq,collection_ir_expr(:i64_and,collection_ir_local('self'),collection_ir_c64(7)),collection_ir_c64(1)),[collection_ir_return(collection_ir_c32(0),collection_ir_local('self'),collection_ir_c64(0))]),collection_ir_kind_arm(12,[collection_ir_return(collection_ir_c32(0),collection_ir_call('vm_float_to_int',collection_ir_local('self')),collection_ir_c64(0))])],
        '%'=>[collection_ir_return(collection_ir_c32(0),collection_ir_call('vm_integer_modulo',collection_ir_local('self'),collection_ir_load(:i64_load,'argv')),collection_ir_c64(0))],
        'slice!'=>[collection_ir_kind_arm(2,[collection_ir_return(collection_ir_call('vm_array_slice_bang',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc')))])],
        'dup'=>[collection_ir_return(collection_ir_call('vm_object_copy',collection_ir_local('self'),collection_ir_c32(0),collection_ir_local('parent')))],
        'clone'=>[collection_ir_return(collection_ir_call('vm_object_copy',collection_ir_local('self'),collection_ir_c32(1),collection_ir_local('parent')))],
        'eql?'=>[collection_ir_return(collection_ir_call('vm_eql',collection_ir_local('self'),collection_ir_load(:i64_load,'argv'),collection_ir_c32(0)))],
        'hash'=>collection_ir_hash_arm,
        'join'=>[collection_ir_return(collection_ir_call('vm_join',collection_ir_local('self'),
          ModuleIR::NativeCollectionRuntimeIR.folded_node(:if,children:[collection_ir_local('argc')],
            bodies:[[collection_ir_load(:i64_load,'argv')],[collection_ir_c64(0)]],results:['i64']),collection_ir_c32(0)))],
        'flatten'=>[collection_ir_if(collection_ir_expr(:i32_or,collection_ir_expr(:i32_eq,collection_ir_local('kind'),collection_ir_c32(2)),collection_ir_expr(:i32_eq,collection_ir_local('kind'),collection_ir_c32(3))),[collection_ir_return(collection_ir_call('vm_flatten',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'),collection_ir_local('parent')))])],
        'inspect'=>[collection_ir_if(collection_ir_local('argc'),[collection_ir_return(collection_ir_c32(1),collection_ir_call('vm_error',collection_ir_c32(argument_error_class)),collection_ir_c64(0))]),collection_ir_return(collection_ir_call('vm_inspect_native',collection_ir_local('self'),collection_ir_c32(0)))],
        'to_s'=>[collection_ir_if(collection_ir_expr(:i32_or,
          collection_ir_expr(:i32_eq,collection_ir_local('kind'),collection_ir_c32(2)),
          collection_ir_expr(:i32_eq,collection_ir_local('kind'),collection_ir_c32(3))),[
            collection_ir_if(collection_ir_local('argc'),[collection_ir_return(collection_ir_c32(1),collection_ir_call('vm_error',collection_ir_c32(argument_error_class)),collection_ir_c64(0))]),
            collection_ir_return(collection_ir_call('vm_inspect_native',collection_ir_local('self'),collection_ir_c32(0)))])],
        'include?'=>collection_ir_include_arm,
        'const_defined?'=>[collection_ir_return(collection_ir_c32(0),collection_ir_expr(:select,collection_ir_c64(6),collection_ir_c64(2),collection_ir_call('vm_constant_defined',collection_ir_call('vm_name',collection_ir_load(:i64_load,'argv')))),collection_ir_c64(0))]
      }
      arms.each do |name,body|
        next if @trim && !@dynamic_names && !@required_builtins.include?(name)
        next if name=='to_s' && scalar_receiver_only?(name)
        @emitted_builtins << name unless @emitted_builtins.include?(name)
        special << collection_ir_arm(name,body)
      end
      nodes+special
    end

    def collection_ir_local(name)=ModuleIR::NativeCollectionRuntimeIR.folded_node(:local_get,arguments:[name])
    def collection_ir_c32(value)=ModuleIR::NativeCollectionRuntimeIR.folded_node(:i32_const,arguments:[value])
    def collection_ir_c64(value)=ModuleIR::NativeCollectionRuntimeIR.folded_node(:i64_const,arguments:[value])
    def collection_ir_expr(op,*children)=ModuleIR::NativeCollectionRuntimeIR.folded_node(op,children:children)
    def collection_ir_call(name,*children)=ModuleIR::NativeCollectionRuntimeIR.folded_node(:call,arguments:[name],children:children)
    def collection_ir_load(op,base,offset=0)=ModuleIR::NativeCollectionRuntimeIR.folded_node(op,arguments:[offset,op.to_s.start_with?('i64') ? 8 : 4],children:[collection_ir_local(base)])
    def collection_ir_return(*values)=ModuleIR::NativeCollectionRuntimeIR.folded_node(:return,children:values)
    def collection_ir_if(condition,body)=ModuleIR::NativeCollectionRuntimeIR.folded_node(:if,children:[condition],bodies:[body])
    def collection_ir_kind_arm(kind,body)=collection_ir_if(collection_ir_expr(:i32_eq,collection_ir_local('kind'),collection_ir_c32(kind)),body)
    def collection_ir_arm(name,body)=collection_ir_if(collection_ir_expr(:i32_eq,collection_ir_local('name'),collection_ir_c32(@symbol_ids.fetch(name))),body)

    def collection_ir_hash_constructor
      class_condition=collection_ir_expr(:i32_eq,collection_ir_load(:i32_load,'p',32),collection_ir_c32(hash_class))
      condition=collection_ir_expr(:i32_and,
        collection_ir_expr(:i32_eq,collection_ir_local('kind'),collection_ir_c32(11)),class_condition)
      store=ModuleIR::NativeCollectionRuntimeIR.folded_node(:i64_store,arguments:[48,8],children:[
        collection_ir_expr(:i32_wrap_i64,collection_ir_local('v')),
        collection_ir_load(:i64_load,'argv')])
      set_hash=ModuleIR::NativeCollectionRuntimeIR.folded_node(:local_set,arguments:['v'],
        children:[collection_ir_call('new_hash',collection_ir_c32(0))])
      [collection_ir_arm('new',[
        collection_ir_if(condition,[set_hash,
          collection_ir_if(collection_ir_local('argc'),[store]),
          collection_ir_return(collection_ir_c32(0),collection_ir_local('v'),collection_ir_c64(0))])
      ])]
    end

    def collection_ir_hash_arm
      [
        collection_ir_call('vm_hash',collection_ir_local('self'),collection_ir_c32(0)),
        ModuleIR::NativeCollectionRuntimeIR.folded_node(:local_set,arguments:['t']),
        ModuleIR::NativeCollectionRuntimeIR.folded_node(:local_set,arguments:['v']),
        ModuleIR::NativeCollectionRuntimeIR.folded_node(:local_set,arguments:['s']),
        collection_ir_return(collection_ir_local('s'),collection_ir_local('v'),
          ModuleIR::NativeCollectionRuntimeIR.folded_node(:if,children:[collection_ir_local('s')],
            bodies:[[collection_ir_local('t')],[collection_ir_c64(0)]],results:['i64']))
      ]
    end

    def collection_ir_include_arm
      arg_ptr=collection_ir_expr(:i32_wrap_i64,collection_ir_load(:i64_load,'argv'))
      class_condition=collection_ir_expr(:i32_and,
        collection_ir_call('vm_class_descendant',collection_ir_load(:i32_load,'p',32),collection_ir_c32(array_class)),
        collection_ir_expr(:i32_eq,
          ModuleIR::NativeCollectionRuntimeIR.folded_node(:i32_load,arguments:[32,4],children:[arg_ptr]),
          collection_ir_c32(cid('Enumerable'))))
      [collection_ir_kind_arm(11,[collection_ir_return(collection_ir_c32(0),collection_ir_expr(:select,collection_ir_c64(6),collection_ir_c64(2),class_condition),collection_ir_c64(0))]),
       collection_ir_kind_arm(1,[collection_ir_return(collection_ir_c32(0),collection_ir_call('vm_string_include',collection_ir_local('self'),collection_ir_load(:i64_load,'argv')),collection_ir_c64(0))])]
    end

    def collection_ir_rewrite_base_nodes(nodes)
      rewrite=->(items){
        items=items.map do |node|
          node.merge('children'=>rewrite.call(node.fetch('children',[])),
            'bodies'=>node.fetch('bodies',[]).map{|body|rewrite.call(body)})
        end
        output=[]; index=0
        while index<items.length
          # GenericGeneratorBuiltinsIR emits stack instructions in postorder.
          # Replace the complete expression and return tuple, preserving status
          # propagation from the multi-value dispatch helpers.
          if items[index,9]&.map{|n|n['op']}==%w[i32_const local_get local_get i64_load local_get i64_load call i64_const return] && items[index+6]['arguments']==['index_set']
            output << collection_ir_call('vm_index_set_dispatch',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'))
            output << collection_ir_expr(:return)
            index+=9; next
          end
          if !scalar_receiver_only?('*') && items[index,7]&.map{|n|n['op']}==%w[i32_const local_get local_get i64_load call i64_const return] && items[index+4]['arguments']==['vm_int_multiply']
            output << collection_ir_call('vm_multiply_dispatch',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'))
            output << collection_ir_expr(:return)
            index+=7; next
          end
          if extended_indices? && items[index,5]&.map{|n|n['op']}==%w[i32_const local_get local_get local_get call] && items[index+4]['arguments']==['vm_array_builtin'] && items[index]['arguments']==[3]
            output << collection_ir_call('vm_array_slice',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'))
            index+=5; next
          end
          output << items[index]; index+=1
        end
        output
      }
      rewrite.call(nodes)
    end
    def rest_entry
      <<~WAT
      (if (i32.and (local.get $spec) (i32.const 3968)) (then unreachable))
      (if (i32.and (local.get $spec) (i32.const 4096)) (then
        (local.set $kw (i32.add (local.get $req) (local.get $opt)))
        (local.set $v (call $new_array (if (result i32) (i32.gt_u (local.get $n) (local.get $kw)) (then (i32.sub (local.get $n) (local.get $kw))) (else (i32.const 0)))))
        (if (i32.gt_u (local.get $n) (local.get $kw)) (then (memory.copy (call $vm_array_data (local.get $v)) (i32.add (local.get $args) (i32.mul (local.get $kw) (i32.const 8))) (i32.mul (i32.sub (local.get $n) (local.get $kw)) (i32.const 8)))))
        (i64.store (i32.add (local.get $regs) (i32.mul (i32.add (local.get $kw) (i32.const 1)) (i32.const 8))) (local.get $v))))
      WAT
    end
    def handler(op)
      case op
      when 'LAMBDA'
        '(local.set $value (call $vm_closure (local.get $b) (local.get $self) (local.get $frame))) (i32.store offset=36 (i32.wrap_i64 (local.get $value)) (i32.const 1)) '+put(a,'(local.get $value)')
      when 'RANGE_INC','RANGE_EXC'
        put(a,"(call $vm_range_new #{reg(a)} #{reg('(i32.add (local.get $a) (i32.const 1))')} (i32.const #{op=='RANGE_EXC' ? 1 : 0}))")
      when 'GETGV'
        put(a,'(i64.load (i32.add (i32.const '+globals_table.to_s+') (i32.mul (i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4)))) (i32.const 8))))')
      when 'SETGV'
        '(i64.store (i32.add (i32.const '+globals_table.to_s+') (i32.mul (i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4)))) (i32.const 8))) '+reg(a)+')'
      when 'ARYSPLAT'
        '(call $vm_splat '+reg(a)+' (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) '+put(a,'(local.get $value)')
      when 'ARYCAT'
        '(call $vm_splat '+reg('(i32.add (local.get $a) (i32.const 1))')+' (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) '+put(a,'(call $vm_add (if (result i64) (i64.eqz '+reg(a)+') (then (call $new_array (i32.const 0))) (else '+reg(a)+')) (local.get $value))')
      when 'ARYPUSH'
        '(local.set $scratch (i32.const 0)) (loop $array_push (if (i32.lt_u (local.get $scratch) (local.get $b)) (then (call $app_array_push '+reg(a)+' '+reg('(i32.add (local.get $a) (i32.add (local.get $scratch) (i32.const 1)))')+') drop (local.set $scratch (i32.add (local.get $scratch) (i32.const 1))) (br $array_push))))'
      when 'HASH'
        super.gsub('(i32.add (i32.wrap_i64 (local.get $value)) (i32.const 40))','(call $vm_hash_data (local.get $value))')
      else;super
      end
    end
    def generic_value_runtime_wat
      super + ModuleIR::NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
        'fields'=>[WatBaseRuntimeIR.value_eq_wrapper_field]).bind.write_fields
    end
    def builtins
      code=super
      code=code.sub('(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const '+array_class.to_s+')))', '(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const '+hash_class.to_s+'))) (then (local.set $v (call $new_hash (i32.const 0))) (if (local.get $argc) (then (i64.store offset=48 (i32.wrap_i64 (local.get $v)) (i64.load (local.get $argv))))) (return (i32.const 0) (local.get $v) (i64.const 0)))) (if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const '+array_class.to_s+')))')

      if extended_indices?
        code=code.gsub('(call $vm_array_builtin (i32.const 3) (local.get $self) (local.get $argv) (local.get $argc))','(call $vm_array_slice (local.get $self) (local.get $argv) (local.get $argc))')
      end
      old='(call $index_set (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv)))'
      code=code.sub(old,'(call $vm_index_set_dispatch (local.get $self) (local.get $argv) (local.get $argc))')
      unless scalar_receiver_only?('*')
        code=code.sub('(call $vm_int_multiply (local.get $self) (i64.load (local.get $argv)))','(call $vm_multiply_dispatch (local.get $self) (local.get $argv) (local.get $argc))')
      end
      # Multi-value exceptions need to reach the VM event path, not be swallowed.
      code=code.sub('(return (i32.const 0) (call $vm_index_set_dispatch (local.get $self) (local.get $argv) (local.get $argc)) (i64.const 0))','(return (call $vm_index_set_dispatch (local.get $self) (local.get $argv) (local.get $argc)))')
      code=code.sub('(return (i32.const 0) (call $vm_multiply_dispatch (local.get $self) (local.get $argv) (local.get $argc)) (i64.const 0))','(return (call $vm_multiply_dispatch (local.get $self) (local.get $argv) (local.get $argc)))')
      arms={
        '!'=>'(return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.or (i64.eqz (local.get $self)) (i64.eq (local.get $self) (i64.const 2)))) (i64.const 0))',
        '-@'=>'(return (i32.const 0) (i64.or (i64.shl (i64.sub (i64.const 0) (i64.shr_s (local.get $self) (i64.const 3))) (i64.const 3)) (i64.const 1)) (i64.const 0))',
        'begin'=>'(if (i32.eq (local.get $kind) (i32.const 13)) (then (return (i32.const 0) (i64.load offset=32 (local.get $p)) (i64.const 0))))',
        'end'=>'(if (i32.eq (local.get $kind) (i32.const 13)) (then (return (i32.const 0) (i64.load offset=40 (local.get $p)) (i64.const 0))))',
        'exclude_end?'=>'(if (i32.eq (local.get $kind) (i32.const 13)) (then (return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.load offset=48 (local.get $p))) (i64.const 0))))',
        'to_int'=>'(if (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1)) (then (return (i32.const 0) (local.get $self) (i64.const 0)))) (if (i32.eq (local.get $kind) (i32.const 12)) (then (return (i32.const 0) (call $vm_float_to_int (local.get $self)) (i64.const 0))))',
        '%'=>'(return (i32.const 0) (call $vm_integer_modulo (local.get $self) (i64.load (local.get $argv))) (i64.const 0))',
        'slice!'=>'(if (i32.eq (local.get $kind) (i32.const 2)) (then (return (call $vm_array_slice_bang (local.get $self) (local.get $argv) (local.get $argc)))))',
        'dup'=>'(return (call $vm_object_copy (local.get $self) (i32.const 0) (local.get $parent)))',
        'clone'=>'(return (call $vm_object_copy (local.get $self) (i32.const 1) (local.get $parent)))',
        'eql?'=>'(return (call $vm_eql (local.get $self) (i64.load (local.get $argv)) (i32.const 0)))',
        'hash'=>'(call $vm_hash (local.get $self) (i32.const 0)) (local.set $t) (local.set $v) (local.set $s) (return (local.get $s) (local.get $v) (if (result i64) (local.get $s) (then (local.get $t)) (else (i64.const 0))))',
        'join'=>'(return (call $vm_join (local.get $self) (if (result i64) (local.get $argc) (then (i64.load (local.get $argv))) (else (i64.const 0))) (i32.const 0)))',
        'flatten'=>'(if (i32.or (i32.eq (local.get $kind) (i32.const 2)) (i32.eq (local.get $kind) (i32.const 3))) (then (return (call $vm_flatten (local.get $self) (local.get $argv) (local.get $argc) (local.get $parent)))))',
        'inspect'=>'(if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const '+argument_error_class.to_s+')) (i64.const 0)))) (return (call $vm_inspect_native (local.get $self) (i32.const 0)))',
        'to_s'=>'(if (i32.or (i32.eq (local.get $kind) (i32.const 2)) (i32.eq (local.get $kind) (i32.const 3))) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const '+argument_error_class.to_s+')) (i64.const 0)))) (return (call $vm_inspect_native (local.get $self) (i32.const 0)))))',
        'include?'=>'(if (i32.eq (local.get $kind) (i32.const 11)) (then (return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.and (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const '+array_class.to_s+')) (i32.eq (i32.load offset=32 (i32.wrap_i64 (i64.load (local.get $argv)))) (i32.const '+cid('Enumerable').to_s+')))) (i64.const 0)))) (if (i32.eq (local.get $kind) (i32.const 1)) (then (return (i32.const 0) (call $vm_string_include (local.get $self) (i64.load (local.get $argv))) (i64.const 0))))',
        'const_defined?'=>'(return (i32.const 0) (select (i64.const 6) (i64.const 2) (call $vm_constant_defined (call $vm_name (i64.load (local.get $argv))))) (i64.const 0))'
      }
      arms.each do |name,body|
        next if @trim && !@dynamic_names && !@required_builtins.include?(name)
        next if name=='to_s' && scalar_receiver_only?(name)
        @emitted_builtins<<name unless @emitted_builtins.include?(name)
        code+="\n(if (i32.eq (local.get $name) #{sid(name)}) (then #{body}))"
      end
      code
    end
    TEXTS={'empty'=>'','true'=>'true','false'=>'false','nil'=>'nil','colon'=>':','array_cycle'=>'[...]','hash_cycle'=>'{...}','array_open'=>'[','array_close'=>']','hash_open'=>'{','hash_close'=>'}','comma_space'=>', ','colon_space'=>': ','arrow'=>' => ','object'=>'#<Object>'}.freeze
    TEXTS.each do |name,value|
      define_method('text_'+name){ at=blob(value.b);(@completion_text_addresses ||= [])<<at; @emission_ir.text(@last_ir_data,origin: "text_#{name}").to_wat }
    end
    def constant_defined
      (@snapshot['classes'].keys+@snapshot.fetch('scalar_constants',{}).keys).uniq.filter_map{|name|id=@symbol_ids[name];id && "(if (i32.eq (local.get $id) (i32.const #{id})) (then (return (i32.const 1))))"}.join
    end
    def native_collection_runtime_fields
      ModuleIR::NativeCollectionRuntimeIR.array_completion_runtime_fields(self)
    end
  end
  GenericGenerator.prepend(ArrayCompletionRuntime)
end

module ChiburuPrototype::ArrayCompletionRuntime
  def native_float_text_fields = ChiburuPrototype::NativeStaticRuntimeIR.float_fields { |bytes| blob(bytes) }
end
