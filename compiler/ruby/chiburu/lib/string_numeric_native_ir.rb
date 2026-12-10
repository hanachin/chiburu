# frozen_string_literal: true
require_relative 'native_template_ir'
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  # Typed integration boundary for string/numeric native code generation.
  # This module has no WAT reader and never accepts source-text snippets.
  module StringNumericNativeIR
    TEMPLATE_ROOT = File.expand_path('native_ir/string_numeric', __dir__).freeze
    TEMPLATE_NAMES = %w[
      base64_kernel binary_float_kernel binary_integer_kernel core_api_v46
      float_text_runtime string_case_runtime string_runtime string_split_aot
      string_web_aot vm_base64_codec vm_format_decimal vm_integer_codec
      vm_scalar_parity
    ].freeze
    STRING_DATA_FUNCTIONS = %w[
      string_copy string_bytesize string_utf8_decode web_string_data web_string_slice
      web_string_space web_string_trim web_string_strip web_string_lstrip
      web_string_rstrip web_string_delete_prefix web_string_delete_suffix
      web_string_identity web_array_join web_split_find web_string_split_limit
      web_string_split web_split_array_get core46_chomp_default core46_chomp
      core46_chop core46_reverse string_boundary string_empty string_prefix
      string_suffix string_includes string_length index_get array_set_existing
      hash_set_existing index_set value_eq vm_original_value_eq string_concat
    ].freeze

    module_function

    def template(name)
      key = name.to_s
      raise ModuleIR::NativeTemplateIR::Invalid, "unknown string/numeric template #{key}" unless TEMPLATE_NAMES.include?(key)
      path = File.join(TEMPLATE_ROOT, "#{key}.json")
      ModuleIR::NativeTemplateIR::Template.load(path)
    end

    def lower(name, constants: {}, sequences: {})
      template(name).lower(constants: constants, sequences: typed_sequences(sequences))
    end

    def write(name, constants: {}, sequences: {})
      template(name).write(constants: constants, sequences: typed_sequences(sequences))
    end

    # Final WAT emission for selected typed definitions. Selection is by
    # semantic function ID, so AOT feature pruning never scans WAT text.
    def folded_function_fields(name, functions:, constants: {})
      path = File.join(TEMPLATE_ROOT, "#{name}.json")
      source = JSON.parse(File.binread(path))
      selected = Array(functions).map(&:to_s)
      source['fields'] = source.fetch('fields').select { |field| selected.include?(field['id']) }
      ModuleIR::NativeFoldedRecipeIR::Template.new(source).bind(constants: constants).write_fields
    end

    def folded_fields(name, constants: {}, sequences: {}, definitions: {}, records: false)
      path = File.join(TEMPLATE_ROOT, "#{name}.json")
      recipe = ModuleIR::NativeFoldedRecipeIR::Template.load(path)
      typed = sequences.to_h do |key, nodes|
        unless nodes.is_a?(Array) && nodes.all? { |node| node.instance_of?(ModuleIR::Instruction) }
          raise ModuleIR::NativeTemplateIR::Invalid, "#{key} must contain typed ModuleIR::Instruction nodes"
        end
        [key.to_s, JSON.parse(JSON.generate(nodes.map(&:record)))]
      end
      binding=recipe.bind(constants: constants, sequences: typed, definitions: definitions)
      records ? binding.bound_fields : binding.write_fields
    end

    # Applies StringRuntime byte-buffer adjustments to bound folded records
    # before they are lowered or written. Records retain nested expression trees.
    def write_folded_records(fields)
      document={'schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields}
      ModuleIR::NativeFoldedRecipeIR::Template.new(document).bind.write_fields
    end

    def transform_string_data_records(fields, all_functions: false)
      transformed=JSON.parse(JSON.generate(fields))
      transformed.each do |field|
        next unless field['kind']=='function'
        if field['id']=='vm_symbol_text_mode'
          field['body']=insert_dynamic_symbol_lookup(field.fetch('body'))
        elsif (all_functions && STRING_DATA_FUNCTIONS.include?(field['id'])) ||
            %w[vm_quote vm_hash vm_string_compare vm_name vm_string_include vm_text_concat vm_hash_set_at].include?(field['id'])
          field['body']=transform_string_record_nodes(field.fetch('body'),field['id'])
        else
          next
        end
        if field['id']=='vm_quote'
          field['body']=rewrite_quote_control_records(field['body'])
          guard=quote_binary_guard_record
          at=field['body'].index{|node|node['op']=='local_set' && node.fetch('arguments',[])==['n']}
          raise ModuleIR::Invalid,'vm_quote folded body has no length initialization' unless at
          field['body'].insert(at,guard)
        end
      end
      transformed
    end

    def insert_dynamic_symbol_lookup(body)
      return body if body.any? { |node| node['op']=='call' && node.fetch('arguments',[]).first=='vm_dynamic_symbol_entry' }
      index=body.index { |node| node['op']=='local_set' && node.fetch('arguments',[])==['id'] }
      raise ModuleIR::Invalid,'vm_symbol_text_mode record has no symbol ID assignment' unless index
      body.dup.insert(index+1,*dynamic_symbol_lookup_record)
    end

    def dynamic_symbol_lookup_record
      get=->(name){record_local(name)}
      constant=->(value){record_node('i32_const',arguments:[value])}
      binary=->(op,*children){record_node(op,children:children)}
      load=->(offset){record_node('i32_load',arguments:[offset,4],children:[get.call('p')])}
      dynamic=record_node('local_set',arguments:['p'],children:[record_call('vm_dynamic_symbol_entry',[get.call('id')])])
      text_value=record_call('string_copy',[
        binary.call('i32_and',load.call(8),constant.call(-2)), load.call(12)])
      text_set=record_node('local_set',arguments:['text'],children:[text_value])
      tagged_label=binary.call('i32_and',get.call('label'),binary.call('i32_and',load.call(8),constant.call(1)))
      quote_return=record_node('return',children:[record_call('vm_quote',[get.call('text')])])
      quote_if=record_node('if',children:[tagged_label],bodies:[[quote_return]],results:[])
      text_return=record_node('return',children:[get.call('text')])
      [dynamic,record_node('if',children:[get.call('p')],bodies:[[text_set,quote_if,text_return]],results:[])]
    end

    def transform_string_record_nodes(nodes,function_id)
      nodes.map do |node|
        children=transform_string_record_nodes(node.fetch('children',[]),function_id)
        bodies=node.fetch('bodies',[]).map{|body|transform_string_record_nodes(body,function_id)}
        args=node.fetch('arguments',[]).dup
        if node['op']=='i32_add' && children.length==2 && children[0]['op']=='local_get' &&
            %w[a b str candidate k].include?(children[0].fetch('arguments',[]).first) &&
            children[1]['op']=='i32_const' && children[1].fetch('arguments',[])==[48]
          node=node.merge('op'=>'call','arguments'=>['vm_string_data_p'],
            'children'=>[children[0]])
          args=['vm_string_data_p'];children=[children[0]]
        elsif node['op']=='i32_add' && children.length==2 && children[0]['op']=='i32_wrap_i64' &&
            record_local?(children[0].fetch('children',[]).first,'v') && children[1]['op']=='i32_const' && children[1].fetch('arguments',[])==[48]
          node=node.merge('op'=>'call','arguments'=>['vm_string_data'],
            'children'=>[children[0].fetch('children').first])
          args=['vm_string_data'];children=[children[0].fetch('children').first]
        elsif node['op']=='i32_add' && (source_variable=quote_source_record_variable(children))
          node=node.merge('op'=>'i32_add','arguments'=>[],
            'children'=>[record_call('vm_string_data',[record_local(source_variable)]),record_local('i')])
          args=[];children=node.fetch('children')
        elsif node['op']=='i32_add' && children.length==2 && children[0]['op']=='i32_wrap_i64' &&
            %w[key self other a b].include?(children[0].dig('children',0,'arguments',0)) &&
            children[1]['op']=='i32_const' && children[1].fetch('arguments',[])==[48]
          node=node.merge('op'=>'call','arguments'=>['vm_string_data'],
            'children'=>[children[0].fetch('children').first])
          args=['vm_string_data'];children=[children[0].fetch('children').first]
        elsif node['op']=='i32_load8_u' && [48,49].include?(args[0]) && string_byte_record_pointer?(children.first)
          args[0]=args[0]==49 ? 1 : 0
          pointer=children.first
          children[0]=record_node('i32_add',children:[record_call('vm_string_data',[pointer.dig('children',0,'children',0)]),pointer.fetch('children')[1]])
        elsif node['op']=='i32_load8_u' && args[0]==48 && string_plain_byte_pointer?(children.first)
          args[0]=0
          pointer=children.first
          children[0]=record_node('i32_add',children:[record_call('vm_string_data_p',[pointer.fetch('children')[0]]),pointer.fetch('children')[1]])
        elsif node['op']=='i32_load8_u' && args[0]==48 && function_id=='vm_string_compare' && string_plain_byte_pointer?(children.first)
          args[0]=0
          pointer=children.first
          children[0]=record_node('i32_add',children:[record_call('vm_string_data_p',[pointer.fetch('children')[0]]),pointer.fetch('children')[1]])
        elsif node['op']=='call' && args.first=='vm_utf8_decode' && function_id=='vm_quote' &&
            children.length==2 && record_local?(children[0],'src')
          args=['vm_string_quote_decode']
          children=[record_local('v'),*children]
        end
        node.merge('arguments'=>args,'children'=>children,'bodies'=>bodies)
      end
    end

    def string_byte_record_pointer?(node)
      node && node['op']=='i32_add' && node.fetch('children',[]).length==2 &&
        node['children'][0]['op']=='i32_wrap_i64' && %w[v self].include?(node.dig('children',0,'children',0,'arguments',0)) &&
        record_local?(node['children'][1],'i')
    end

    def string_plain_byte_pointer?(node)
      node && node['op']=='i32_add' && node.fetch('children',[]).length==2 &&
        %w[p q].include?(node['children'][0].fetch('arguments',[]).first) && node['children'][0]['op']=='local_get' &&
        node['children'][1]['op']=='local_get' && node['children'][1].fetch('arguments',[])==['i']
    end

    def quote_source_record_pointer?(children)
      !quote_source_record_variable(children).nil?
    end

    def quote_source_record_variable(children)
      return nil unless children.length==2 && children[0]['op']=='i32_wrap_i64' &&
        %w[v self].include?(children.dig(0,'children',0,'arguments',0)) && children[1]['op']=='i32_add' &&
        children[1].fetch('children',[]).length==2 && children[1]['children'][0]['op']=='i32_const' &&
        children[1]['children'][0].fetch('arguments',[])==[48] && record_local?(children[1]['children'][1],'i')
      children.dig(0,'children',0,'arguments',0)
    end

    def rewrite_quote_control_records(nodes)
      result=[];index=0
      while index<nodes.length
        a,b,c,d=nodes[index,4]
        if record_store_byte?(a,0,92) && record_store_byte?(b,1,120) && record_store_hex?(c,2) && record_increment?(d,'j',3)
          result << a << record_store_byte(b,1,117) << record_store_byte(b,2,48) << record_store_byte(b,3,48)
          result << record_store_hex(c,4) << record_increment(d,'j',5)
          index+=4
        else
          node=nodes[index]
          result << if node.fetch('bodies',[]).empty?
            node
          else
            node.merge('bodies'=>node.fetch('bodies').map{|body|rewrite_quote_control_records(body)})
          end
          index+=1
        end
      end
      result
    end

    def quote_binary_guard_record
      load=record_node('i32_load',arguments:[4,4],children:[record_node('i32_wrap_i64',children:[record_local('v')])])
      condition=record_node('i32_and',children:[load,record_node('i32_const',arguments:[12])])
      returned=record_node('return',children:[record_call('vm_string_binary_quote',[record_local('v')])])
      record_node('if',children:[condition],bodies:[[returned]],results:[])
    end

    def record_store_byte?(node,offset,value)
      node && node['op']=='i32_store8' && node.fetch('arguments',[])[0]==offset && node.fetch('children',[]).last&.dig('op')=='i32_const' && node['children'].last.fetch('arguments',[])==[value]
    end
    def record_store_byte(node,offset,value)
      record_node('i32_store8',arguments:[offset,1],children:[node.fetch('children').first,record_node('i32_const',arguments:[value])])
    end
    def record_store_hex?(node,offset)
      node && node['op']=='i32_store8' && node.fetch('arguments',[])[0]==offset && node.fetch('children',[]).last&.then{|child|child['op']=='call' && child.fetch('arguments',[]).first=='vm_hex'}
    end
    def record_store_hex(node,offset)
      record_node('i32_store8',arguments:[offset,1],children:node.fetch('children'))
    end
    def record_increment?(node,name,value)
      node && node['op']=='local_set' && node.fetch('arguments',[])==[name] && node.fetch('children',[]).first&.then{|child|child['op']=='i32_add' && child.fetch('children',[]).last&.then{|constant|constant['op']=='i32_const' && constant.fetch('arguments',[])==[value]}}
    end
    def record_increment(node,name,value)
      add=node.fetch('children').first
      record_node('local_set',arguments:[name],children:[record_node('i32_add',children:[add.fetch('children').first,record_node('i32_const',arguments:[value])])])
    end
    def record_local(name) = record_node('local_get',arguments:[name])
    def record_local?(node,name) = node && node['op']=='local_get' && node.fetch('arguments',[])==[name]
    def record_call(name,children) = record_node('call',arguments:[name],children:children)
    def record_node(op,arguments:[],children:[],bodies:[],results:[]) = {'op'=>op,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}

    def integer_chr_encoding_fields(encoding_class:, name_symbol:)
      folded_fields('integer_chr_encoding',
        constants: {encoding_class: exact_integer(encoding_class), name_symbol: exact_integer(name_symbol)})
    end

    def app_scalar_runtime_fields(records: false)
      folded_fields('app_scalar_runtime', records: records)
    end

    def string_case_runtime_fields(entries:, argument_error:)
      folded_fields('folded_string_case_runtime', constants: {argument_error: exact_integer(argument_error)},
        sequences: {case_tables: case_table_sequence(entries)})
    end

    def string_runtime_fields(constants:, quote_pairs:)
      quote = quote_escape_sequence(quote_pairs,
        byte_local: 'c', escape_local: 'escape')
      path=File.join(TEMPLATE_ROOT,'folded_string_runtime.json')
      recipe=ModuleIR::NativeFoldedRecipeIR::Template.load(path)
      recipe.bind(constants:constants,sequences:{binary_quote_escapes:quote}).write_fields
    end

    def string_encode_runtime_fields(blob:, class_id:, name_symbol:)
      constants = {}
      {label_utf8: 'utf-8', label_utf8_short: 'utf8', label_us_ascii: 'us-ascii',
       label_ascii: 'ascii', label_binary_long: 'ascii-8bit', label_binary: 'binary'}.each do |key, text|
        constants[key] = exact_integer(blob.call(text.b))
      end
      constants[:encoding_class_nonzero] = exact_integer(class_id.call('Encoding'))
      constants[:encoding_class_descendant] = exact_integer(class_id.call('Encoding'))
      constants[:argument_error_target] = exact_integer(class_id.call('ArgumentError'))
      constants[:unknown_encoding_target] = exact_integer(blob.call('unknown encoding'.b))
      constants[:argument_error_source] = exact_integer(class_id.call('ArgumentError'))
      constants[:unknown_encoding_source] = exact_integer(blob.call('unknown encoding'.b))
      [
        [:invalid_us_ascii_class, 'Encoding::InvalidByteSequenceError', :invalid_us_ascii_message, 'invalid byte sequence in US-ASCII'],
        [:binary_to_utf8_class, 'Encoding::UndefinedConversionError', :binary_to_utf8_message, 'conversion from ASCII-8BIT to UTF-8 not supported'],
        [:invalid_utf8_class, 'Encoding::InvalidByteSequenceError', :invalid_utf8_message, 'invalid byte sequence in UTF-8'],
        [:utf8_to_ascii_class, 'Encoding::UndefinedConversionError', :utf8_to_ascii_message, 'conversion from UTF-8 to US-ASCII not supported']
      ].each do |class_key, class_name, message_key, message|
        constants[class_key] = exact_integer(class_id.call(class_name))
        constants[message_key] = exact_integer(blob.call(message.b))
      end
      constants[:name_symbol] = exact_integer(name_symbol)
      folded_fields('folded_string_encode_runtime', constants: constants)
    end

    def arithmetic_runtime_fields(zero_division_error:)
      folded_fields('arithmetic_runtime', constants: {zero_division_error: exact_integer(zero_division_error)})
    end

    def write_fields(name, functions: nil, constants: {}, sequences: {})
      doc = template(name)
      return doc.write_fields(constants: constants, sequences: typed_sequences(sequences), include_memories: false) unless functions
      selected = Array(functions).map(&:to_s)
      lowered = selected.map { |id| doc.function(id, constants: constants, sequences: typed_sequences(sequences)) }
      writer = ModuleIR::WatWriter.new
      names = {}
      lowered.each_with_index { |fn, n| names[[:function, fn.id]] = "$n#{n}" }
      lowered.each do |fn|
        fn.each_instruction do |node|
          node.arguments.grep(ModuleIR::Ref).each { |ref| names[[ref.kind, ref.id]] ||= "$#{ref.id}" }
        end
      end
      writer.instance_variable_set(:@program, nil)
      writer.instance_variable_set(:@names, names)
      fields = lowered.map { |fn| writer.send(:definition, fn) }.join("\n")
      lowered.each_with_index.reduce(fields) { |text, (fn, n)| text.gsub("$n#{n}", "$#{fn.id}") }
    end

    # Dynamic emitters return typed instruction arrays here. The validation is
    # intentionally strict so a producer cannot smuggle WAT strings into IR.
    def typed_sequences(sequences)
      sequences.to_h do |name, instructions|
        unless instructions.is_a?(Array) && instructions.all? { |node| node.instance_of?(ModuleIR::Instruction) }
          raise ModuleIR::NativeTemplateIR::Invalid, "#{name} must contain typed ModuleIR::Instruction nodes"
        end
        [name.to_s, instructions.freeze]
      end.freeze
    end

    # Used by selector-driven emitters (app_scalar_runtime and arithmetic
    # lowering) to construct semantic functions without rendering intermediate
    # WAT. Callers supply semantic IDs and typed instruction bodies.
    def function(id:, params:, results:, locals: [], body:, origin: {})
      nodes = typed_sequences(body: body).fetch('body')
      ModuleIR::Function.new(id: id.to_s, params: params, results: results,
        locals: locals, body: nodes, origin: origin)
    end

    # Ordered module composition for emitters that select feature subsets.
    # Inputs are template names followed by directly generated typed functions.
    def program(names:, constants: {}, sequences: {}, functions: [], globals: [], memories: [], exports: {})
      definitions = names.flat_map do |name|
        doc = template(name)
        lowered = doc.lower(constants: constants, sequences: typed_sequences(sequences))
        lowered + doc.resolved_globals(constants)
      end
      definitions.concat(functions)
      definitions.concat(globals)
      definitions.concat(memories)
      ids = definitions.map { |definition| [definition.kind, definition.id] }
      raise ModuleIR::Invalid, 'duplicate semantic definition IDs' unless ids.uniq.size == ids.size
      refs = definitions.to_h { |definition| [[definition.kind, definition.id], ModuleIR::Ref.new(definition.kind, definition.id)] }
      export_refs = exports.to_h do |name, target|
        kind, id = target
        [[name.to_s, refs.fetch([kind.to_sym, id.to_s])]]
      end
      ModuleIR::Program.new(definitions: definitions, exports: export_refs)
    end

    def write_program(program)
      text = ModuleIR::WatWriter.new.write(program)
      allocation = program.definitions.each_with_index.to_h { |definition, index| ["$n#{index}", "$#{definition.id}"] }
      text.gsub(/\$n\d+\b/) { |name| allocation.fetch(name) { raise ModuleIR::Invalid, "unknown writer symbol #{name}" } }
    end

    # Numeric list holes (for generated case/range tables) are sequences of
    # typed constants. Each value remains an exact Ruby Integer until final IR
    # lowering/writing, and preserves its original row order.
    def integer_sequence(values, type: :i32)
      opcode = {i32: :i32_const, i64: :i64_const}.fetch(type.to_sym) do
        raise ArgumentError, 'integer sequence type must be i32 or i64'
      end
      values.map { |value| int(opcode, value) }.freeze
    end

    # Replaces StringRuntime's old table-selection WAT interpolation with
    # nested typed control-flow instructions. Entries retain source order.
    def case_table_sequence(entries)
      entries.map do |entry|
        mode, address, length = entry.values_at(:mode, :address, :length)
        [i32(:local_get, 0), int(:i32_const, exact_integer(mode)), instruction(:i32_eq),
          control(:if, then_body: [int(:i32_const, address), int(:i32_const, length), instruction(:return)])]
      end.flatten.freeze
    end

    # Typed equivalent of ArrayCompletionRuntime#quote_escapes with locals
    # remapped by the target function's semantic local-name table.
    def quote_escape_sequence(pairs, byte_local:, escape_local:)
      pairs.map do |byte, escape|
        condition=record_node('i32_eq',children:[record_local(byte_local),
          record_node('i32_const',arguments:[exact_integer(byte)])])
        set_escape=record_node('local_set',arguments:[escape_local],children:[
          record_node('i32_const',arguments:[exact_integer(escape)])])
        record_node('if',children:[condition],bodies:[[set_escape]],results:[])
      end.freeze
    end

    def local_index(template_name, function_id, name)
      metadata = template(template_name).metadata.fetch(function_id.to_s) do
        raise ModuleIR::NativeTemplateIR::Invalid, "unknown function #{function_id} in #{template_name}"
      end
      names = metadata.fetch('param_names') + metadata.fetch('local_names')
      index = names.index(name.to_s)
      raise ModuleIR::NativeTemplateIR::Invalid, "unknown local #{name} in #{function_id}" unless index
      index
    end

    def control(op, then_body:, else_body: nil, results: [])
      bodies = [then_body]
      bodies << else_body if else_body
      ModuleIR::Instruction.new(op, bodies: bodies, results: results)
    end

    def i32(op, index)
      ModuleIR::Instruction.new(op, arguments: [index])
    end

    def exact_integer(value)
      raise ArgumentError, 'native IR constants must be exact integers' unless value.instance_of?(Integer)
      value
    end

    def instruction(op, *arguments, bodies: [], results: [], origin: {})
      ModuleIR::Instruction.new(op, arguments: arguments, bodies: bodies,
        results: results, origin: origin)
    end

    def int(op, value)
      raise ArgumentError, 'integer constants must be exact Integer values' unless value.instance_of?(Integer)
      instruction(op, value)
    end
  end
end
