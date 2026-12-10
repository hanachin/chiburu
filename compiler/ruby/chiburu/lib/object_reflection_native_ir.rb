# frozen_string_literal: true
require_relative 'object_native_ir'

module ChiburuPrototype
  module ObjectNativeIR
    module_function

    def folded_fields(fields)
      ModuleIR::NativeFoldedRecipeIR::Template.new(
        {'schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields}
      ).bind.write_fields
    end

    def if_result(condition,yes,no,type)
      node('if',children:[condition],bodies:[[yes],[no]],results:[type.to_s])
    end

    def text_copy(pointer,length)
      call('string_copy',lit(:i32,pointer),lit(:i32,length))
    end

    def reflection_message_fields(generator)
      # Match legacy reflection_text call order. `blob` allocates a distinct
      # source string for every former Ruby interpolation occurrence.
      strings={}
      add=lambda do |key,value|
        bytes=value.b;strings[key]=[generator.blob(bytes),bytes.bytesize]
      end
      ['undefined method ','private method ','protected method ',
       'undefined local variable or method ','super: no superclass method '].each_with_index { |value,i| add.call("choice#{i}",value) }
      {'nil'=>'nil','true'=>'true','false'=>'false','instance'=>'an instance of ',
       'suffix_called'=>"' called for ",'suffix_for'=>"' for ",'quote_missing'=>"'",
       'quote_wrong'=>"'",'wrong_suffix'=>"' is not allowed as a constant variable name",
       'constant'=>'constant ','separator'=>'::','not_defined'=>' not defined'}.each { |key,value| add.call(key,value) }

      eq=lambda { |left,right| bin(:i32_eq,left,right) }
      receiver_body=[
        if_node(eq.call(call('vm_kind',get('self')),lit(:i32,11)),[return_node(call('vm_object_default_text',get('self')))]),
        if_node(node('i64_eqz',children:[get('self')]),[return_node(text_copy(*strings.fetch('nil')))]),
        if_node(bin(:i64_eq,get('self'),lit(:i64,6)),[return_node(text_copy(*strings.fetch('true')))]),
        if_node(bin(:i64_eq,get('self'),lit(:i64,2)),[return_node(text_copy(*strings.fetch('false')))]),
        call('string_concat',text_copy(*strings.fetch('instance')),
          call('vm_object_default_text',call('vm_class_value',call('vm_class',get('self')))))
      ]
      prefix_cases=(0..4).map do |reason|
        if_node(eq.call(get('reason'),lit(:i32,reason)),[
          set_local('prefix',text_copy(*strings.fetch("choice#{reason}")))
        ])
      end
      suffix_condition=bin(:i32_or,eq.call(get('reason'),lit(:i32,1)),eq.call(get('reason'),lit(:i32,2)))
      suffix=if_result(suffix_condition,text_copy(*strings.fetch('suffix_called')),text_copy(*strings.fetch('suffix_for')),:i64)
      symbol=node('i64_or',children:[node('i64_shl',children:[node('i64_extend_i32_u',children:[get('name')]),lit(:i64,3)]),lit(:i64,3)])
      missing_message=call('string_concat',
        call('string_concat',
          call('string_concat',
            call('string_concat',get('prefix'),text_copy(*strings.fetch('quote_missing'))),
            call('vm_symbol_text',symbol)),get('suffix')),
        call('vm_object_receiver_description',get('self')))
      missing_body=[*prefix_cases,set_local('suffix',suffix),missing_message]

      name_symbol=node('i64_or',children:[node('i64_shl',children:[node('i64_extend_i32_u',children:[get('name')]),lit(:i64,3)]),lit(:i64,3)])
      name_text=call('vm_symbol_text',get('symbol'))
      wrong=call('string_concat',call('string_concat',text_copy(*strings.fetch('quote_wrong')),get('name_text')),text_copy(*strings.fetch('wrong_suffix')))
      owner_name=call('string_concat',
        call('string_concat',
          call('string_concat',
            call('string_concat',text_copy(*strings.fetch('constant')),
              call('vm_object_default_text',call('vm_class_value',get('owner')))),
            text_copy(*strings.fetch('separator'))),get('name_text')),
        text_copy(*strings.fetch('not_defined')))
      remove_message=if_result(get('wrong'),wrong,owner_name,:i64)
      remove_body=[set_local('symbol',name_symbol),set_local('name_text',name_text),set_local('message',remove_message),
        call('vm_exception_new',lit(:i32,generator.name_error_class),get('message'),lit(:i32,1),get('symbol'),lit(:i64,0))]
      [
        {'kind'=>'function','id'=>'vm_object_receiver_description','params'=>[['self','i64']],
          'results'=>['i64'],'locals'=>[],'exports'=>[],'body'=>receiver_body},
        {'kind'=>'function','id'=>'vm_object_missing_message','params'=>[['self','i64'],['name','i32'],['reason','i32']],
          'results'=>['i64'],'locals'=>[['prefix','i64'],['suffix','i64']],'exports'=>[],'body'=>missing_body},
        {'kind'=>'function','id'=>'vm_object_remove_constant_error','params'=>[['owner','i32'],['name','i32'],['wrong','i32']],
          'results'=>['i64'],'locals'=>[['symbol','i64'],['name_text','i64'],['message','i64']],'exports'=>[],'body'=>remove_body}
      ]
    end

    def inspect_runtime_fields(generator)
      # Dynamic source/signature tables are assembled from typed constants and
      # structural loads; text bytes are still allocated once per old call.
      active=generator.instance_variable_get(:@active_ireps)
      text_blobs={}
      text_pointer=lambda do |value|
        bytes=value.b
        text_blobs[bytes] ||= generator.blob(bytes)
      end
      location_rows=[];signature_rows=[]
      has_locations=active.any? { |row| row['source_location'] }
      table_mode=ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
      if table_mode
        count=(active.map { |row| row['id'] }.max || -1)+1
        location_rows=Array.new(count){[0,0]};signature_rows=Array.new(count){[0,0]}
        active.each do |row|
          id=row.fetch('id');location=row['source_location']
          if location
            value=" #{location[0]}:#{location[1]}".b
            location_rows[id]=[text_pointer.call(value),value.bytesize]
          end
          if has_locations && row.fetch('instructions',[]).first&.[]('op')=='ENTER'
            value=ProcMetadata.inspect_signature(row).b
            signature_rows[id]=[text_pointer.call(value),value.bytesize]
          end
        end
        location_table=generator.blob(location_rows.flatten.pack('V*'))
        signature_table=generator.blob(signature_rows.flatten.pack('V*'))
        location_default=generator.blob(''.b);signature_default=generator.blob('*'.b)
        local_p=[['p','i32']]
        table_function=lambda do |id,table,count_value,default,default_length|
          address=bin(:i32_add,lit(:i32,table),bin(:i32_mul,get('id'),lit(:i32,8)))
          guard=if_node(bin(:i32_lt_u,get('id'),lit(:i32,count_value)),[
            set_local('p',address),
            if_node(load(:i32_load,get('p')),[return_node(call('string_copy',load(:i32_load,get('p')),load(:i32_load,get('p'),4)))] )
          ])
          {'kind'=>'function','id'=>id,'params'=>[['id','i32']],'results'=>['i64'],'locals'=>local_p,
            'exports'=>[],'body'=>[guard,text_copy(default,default_length)]}
        end
        location_field=table_function.call('vm_inspect_location',location_table,count,location_default,0)
        signature_field=table_function.call('vm_inspect_signature',signature_table,count,signature_default,1)
      else
        # Legacy non-table form allocates each location branch, then each
        # signature branch, then the empty and wildcard defaults.
        loc_arms=active.filter_map do |row|
          location=row['source_location'];next unless location
          value=" #{location[0]}:#{location[1]}".b
          if_node(bin(:i32_eq,get('id'),lit(:i32,row.fetch('id'))),[return_node(text_copy(generator.blob(value),value.bytesize))])
        end
        sig_arms=active.filter_map do |row|
          next unless has_locations && row.fetch('instructions',[]).first&.[]('op')=='ENTER'
          value=ProcMetadata.inspect_signature(row).b
          if_node(bin(:i32_eq,get('id'),lit(:i32,row.fetch('id'))),[return_node(text_copy(generator.blob(value),value.bytesize))])
        end
        default_location=generator.blob(''.b);default_signature=generator.blob('*'.b)
        location_field={'kind'=>'function','id'=>'vm_inspect_location','params'=>[['id','i32']],
          'results'=>['i64'],'locals'=>[],'exports'=>[],'body'=>[*loc_arms,text_copy(default_location,0)]}
        signature_field={'kind'=>'function','id'=>'vm_inspect_signature','params'=>[['id','i32']],
          'results'=>['i64'],'locals'=>[],'exports'=>[],'body'=>[*sig_arms,text_copy(default_signature,1)]}
      end
      method_field=method_inspect_field(generator)
      folded_fields([location_field,signature_field,method_field])
    end

    def method_inspect_field(generator)
      # Keep the old literal allocation order for the formatter's punctuation.
      punctuation={}
      {'separator'=>'#','unbound'=>'#<UnboundMethod: ','method'=>'#<Method: ',
       'dot'=>'.','owner_open'=>'(','owner_close'=>')','open'=>'(','close'=>')','end'=>'>'}.each do |key,value|
        bytes=value.b;punctuation[key]=[generator.blob(bytes),bytes.bytesize]
      end
      p=get('p');owner=get('owner')
      bound=node('i32_eqz',children:[load(:i32_load,p,36)])
      flags=call('vm_object_class_flags',owner)
      class_flag=bin(:i32_and,flags,lit(:i32,2))
      singleton=if_node(class_flag,[
        set_local('label',call('vm_object_default_text',load(:i64_load,p,40,8))),
        set_local('separator',text_copy(*punctuation.fetch('dot')))
      ])
      owner_class=call('vm_class',load(:i64_load,p,40,8))
      regular=bin(:i32_and,
        node('i32_eqz',children:[bin(:i32_and,call('vm_object_class_flags',owner),lit(:i32,1))]),
        bin(:i32_ne,owner_class,owner))
      wrapped_label=if_node(regular,[
        set_local('out',call('vm_object_default_text',call('vm_class_value',owner_class))),
        set_local('out',call('string_concat',get('out'),text_copy(*punctuation.fetch('owner_open')))),
        set_local('label',call('string_concat',call('string_concat',get('out'),get('label')),text_copy(*punctuation.fetch('owner_close'))))
      ])
      nested=[singleton.merge('bodies'=>[singleton.fetch('bodies').first,[wrapped_label]])]
      symbol=node('i64_or',children:[node('i64_shl',children:[node('i64_extend_i32_u',children:[load(:i32_load,p,52)]),lit(:i64,3)]),lit(:i64,3)])
      prefix=if_result(load(:i32_load,p,36),text_copy(*punctuation.fetch('unbound')),text_copy(*punctuation.fetch('method')),:i64)
      initial=[set_local('p',node('i32_wrap_i64',children:[get('self')])),set_local('owner',load(:i32_load,p,48)),
        set_local('label',call('vm_object_default_text',call('vm_class_value',owner))),
        set_local('separator',text_copy(*punctuation.fetch('separator'))),
        set_local('prefix',prefix),if_node(bound,nested)]
      first=call('string_concat',call('string_concat',call('string_concat',get('prefix'),get('label')),get('separator')),call('vm_symbol_text',symbol))
      second=call('string_concat',call('string_concat',call('string_concat',get('out'),text_copy(*punctuation.fetch('open'))),call('vm_inspect_signature',load(:i32_load,p,32))),text_copy(*punctuation.fetch('close')))
      final=call('string_concat',call('string_concat',get('out'),call('vm_inspect_location',load(:i32_load,p,32))),text_copy(*punctuation.fetch('end')))
      {'kind'=>'function','id'=>'vm_object_method_inspect','params'=>[['self','i64']],
        'results'=>['i64'],'locals'=>[['p','i32'],['owner','i32'],['label','i64'],['prefix','i64'],['separator','i64'],['out','i64']],
        'exports'=>[],'body'=>[*initial,set_local('out',first),set_local('out',second),final]}
    end
  end
end
