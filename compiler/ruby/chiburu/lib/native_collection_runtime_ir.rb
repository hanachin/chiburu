# frozen_string_literal: true

require_relative 'native_template_ir'
require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  module ModuleIR
    # Structural collection recipes and the typed fragments used by dynamic
    # ARRAY/HASH emitters. Nothing in this module reads or rewrites WAT.
    module NativeCollectionRuntimeIR
      module_function

      COLLECTION_TEMPLATE_DIR = File.join(__dir__, 'native_templates', 'collections').freeze
      FOLDED_TEMPLATE_DIR = File.join(COLLECTION_TEMPLATE_DIR, 'folded').freeze

      def load_template(name)
        raise Invalid, 'invalid collection template name' unless /\A[a-z0-9_]+\z/.match?(name.to_s)
        NativeFoldedRecipeIR::Template.load(File.join(FOLDED_TEMPLATE_DIR, "#{name}.json"))
      end

      def write_template(name, constants: {}, sequences: {}, definitions: {}, field_ids: nil, string_data: false, records: false)
        template = load_template(name)
        if field_ids
          wanted = field_ids.map(&:to_s)
          selected = template.document.fetch('fields').select do |field|
            wanted.include?(field['id']) || (field['kind']=='global' && field.fetch('exports',[]).any? { |export| wanted.include?(export) })
          end
          template = NativeFoldedRecipeIR::Template.new(template.document.merge('fields'=>selected))
        end
        if string_data
          require_relative 'string_numeric_native_ir'
          fields=ChiburuPrototype::StringNumericNativeIR.transform_string_data_records(template.document.fetch('fields'),all_functions:true)
          template=NativeFoldedRecipeIR::Template.new(template.document.merge('fields'=>fields))
        end
        binding=template.bind(constants: constants, sequences: sequences, definitions: definitions)
        records ? binding.bound_fields : binding.write_fields
      end

      def write_app_collection_runtime_fields(generator, records: false)
        template=load_template('app_collections_runtime')
        fields=Marshal.load(Marshal.dump(template.document.fetch('fields')))
        if generator.instance_variable_get(:@native_collection_gap)
          field=fields.find{|item|item['id']=='app_array_set'}
          raise Invalid,'app_array_set value store structural site changed' unless field
          body=field.fetch('body')
          store=body.index{|node|node['op']=='i64_store' && node.fetch('children',[]).last&.dig('op')=='local_get' && node.dig('children',-1,'arguments')==['value']}
          raise Invalid,'app_array_set value store structural site changed' unless store
          get=->(name){folded_node(:local_get,arguments:[name])}
          c32=->(value){folded_node(:i32_const,arguments:[value])}
          c64=->(value){folded_node(:i64_const,arguments:[value])}
          expr=->(op,*children){folded_node(op,children:children)}
          load=->(offset,p){folded_node(:i32_load,arguments:[offset,4],children:[p])}
          pointer=expr.call(:i32_add,load.call(40,get.call('p')),expr.call(:i32_mul,load.call(32,get.call('p')),c32.call(8)))
          length=load.call(32,get.call('p'))
          count=expr.call(:i32_mul,expr.call(:i32_sub,expr.call(:i32_wrap_i64,get.call('n')),load.call(32,get.call('p'))),c32.call(8))
          fill=folded_node(:memory_fill,children:[pointer,c32.call(0),count])
          guard=folded_node(:if,children:[expr.call(:i64_gt_u,get.call('n'),expr.call(:i64_extend_i32_u,length))],bodies:[[fill]])
          body.insert(store,guard)
        end
        binding=NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>fields).bind
        records ? binding.bound_fields : binding.write_fields
      end

      def write_hash_runtime_fields(generator)
        common = {frozen_error_class: generator.frozen_error_class,
          type_error_class: generator.type_error_class, argument_error_class: generator.argument_error_class,
          runtime_error_class: generator.runtime_error_class}
        access = write_template('hash_access_runtime', constants: common.merge(
          records: generator.instance_variable_get(:@records),
          call: generator.instance_variable_get(:@symbol_ids).fetch('call'),
          'eql?'=>generator.instance_variable_get(:@symbol_ids).fetch('eql?'),
          '=='=>generator.instance_variable_get(:@symbol_ids).fetch('==')))
        ids = generator.instance_variable_get(:@symbol_ids)
        shortcut = generator.instance_variable_get(:@snapshot).fetch('methods').key?('Symbol#eql?') ? [] : symbol_eql_shortcut_sequence
        equality = write_template('hash_equal_runtime', constants: {
          'eql?'=>ids.fetch('eql?'), '=='=>ids.fetch('=='),
          to_hash: ids.fetch('to_hash'), to_ary: ids.fetch('to_ary')},
          sequences: {symbol_eql_shortcut: shortcut})
        keys = write_template('hash_key_runtime', constants: common.merge(
          hash: ids.fetch('hash'), 'eql?'=>ids.fetch('eql?'), '__to_int'=>ids.fetch('__to_int')))
        format = write_template('hash_format_runtime', constants: {
          argument_error_class: generator.argument_error_class, type_error_class: generator.type_error_class,
          to_ary: ids.fetch('to_ary'), '__to_int'=>ids.fetch('__to_int')})
        core = write_hash_core_storage_fields(generator, common.merge(
          to_hash: ids.fetch('to_hash'), to_ary: ids.fetch('to_ary')))
        access + equality + keys + format + core
      end

      # Bind and transform the hash conversion recipe before the writer runs.
      # This is the typed equivalent of the old callback-suspension insertion
      # after vm_send's status/value/extra assignments.
      def write_hash_core_storage_fields(generator, constants)
        template=load_template('hash_core_storage')
        binding=template.bind(constants:constants)
        fields=binding.fields.map do |field|
          field.merge('body'=>binding.nodes(field.fetch('body')))
        end
        # The legacy StringRuntime stage rewrote these two source addresses.
        # Preserve that exact behavior, including the untouched destination v.
        if generator.respond_to?(:string_data_reads)
          fields=hash_core_string_source_addresses(fields)
        end
        fields=hash_core_conversion_continuation(fields) if generator.instance_variable_get(:@enum_continuation)
        NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir',
          'version'=>1,'fields'=>fields).bind.write_fields
      end

      def hash_core_string_source_addresses(fields)
        visit=lambda do |node|
          copy=node.merge('children'=>node.fetch('children',[]).map{|child|visit.call(child)},
            'bodies'=>node.fetch('bodies',[]).map{|body|body.map{|child|visit.call(child)}})
          children=copy.fetch('children')
          if copy['op']=='i32_add' && children.length==2 && children[0]['op']=='i32_wrap_i64' &&
              children[1]['op']=='i32_const' && children[1]['arguments']==[48] &&
              %w[self other].include?(children[0].dig('children',0,'arguments',0))
            copy.merge('op'=>'call','arguments'=>['vm_string_data'],'children'=>children[0].fetch('children'))
          else
            copy
          end
        end
        fields.map do |field|
          if %w[vm_core_hash_replace vm_core_hash_copy].include?(field['id'])
            field.merge('body'=>field.fetch('body').map{|node|visit.call(node)})
          else
            field
          end
        end
      end

      def hash_core_conversion_continuation(fields)
        fields=Marshal.load(Marshal.dump(fields))
        field=fields.find{|item|item['id']=='vm_core_try_conversion'}
        raise Invalid,'vm_core_try_conversion continuation insertion site changed' unless field
        body=field.fetch('body')
        index=body.index{|item|item['op']=='local_set' && item.fetch('arguments',[])==['s']}
        raise Invalid,'vm_core_try_conversion status assignment changed' unless index
        get=->(name){folded_node(:local_get,arguments:[name])}
        c32=->(value){folded_node(:i32_const,arguments:[value])}
        c64=->(value){folded_node(:i64_const,arguments:[value])}
        condition=folded_node(:i32_eq,children:[get.call('s'),c32.call(7)])
        call=folded_node(:call,arguments:['vm_native_post'],children:[get.call('s'),get.call('v'),
          get.call('t'),c64.call(0),c32.call(2),get.call('kind')])
        guard=folded_node(:if,children:[condition],bodies:[[folded_node(:return,children:[call])]])
        body.insert(index+1,guard)
        fields
      end

      def write_app_hash_overlay_fields(generator, records: false)
        fields=write_template('hash_api_runtime', records: records)
        if generator.instance_variable_get(:@native_array_equality_used)
          fields+=write_template('array_equality_aot', records: records)
        end
        snapshot=generator.instance_variable_get(:@snapshot)
        key_error=snapshot.dig('classes','KeyError','id') || 0
        error={'kind'=>'function','id'=>'new_hash_key_error','params'=>[['message','i64']],
          'results'=>['i64'],'locals'=>[['p','i32']],'exports'=>[],
          'body'=>[
            folded_node(:local_set,arguments:['p'],children:[folded_node(:call,arguments:['alloc'],children:[folded_node(:i32_const,arguments:[40])])]),
            folded_node(:call,arguments:['init_header'],children:[folded_node(:local_get,arguments:['p']),folded_node(:i32_const,arguments:[7]),folded_node(:i32_const,arguments:[8])]),
            folded_node(:i32_store,arguments:[8,4],children:[folded_node(:local_get,arguments:['p']),folded_node(:i32_const,arguments:[key_error])]),
            folded_node(:i64_store,arguments:[32,8],children:[folded_node(:local_get,arguments:['p']),folded_node(:local_get,arguments:['message'])]),
            folded_node(:i64_extend_i32_u,children:[folded_node(:local_get,arguments:['p'])])
          ]}
        binding=NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,'fields'=>[error]).bind
        fields+=records ? binding.bound_fields : binding.write_fields
        fields
      end

      # Bound constructor records remain nested folded nodes so continuation
      # changes can be applied before the final WAT writer runs.
      def array_callback_constructor_records(generator, continuation: false)
        ids = generator.instance_variable_get(:@symbol_ids)
        constants = {argument_error_class: generator.argument_error_class,
          type_error_class: generator.type_error_class, frozen_error_class: generator.frozen_error_class,
          call_symbol: ids.fetch('call')}
        template = NativeFoldedRecipeIR::Template.load(File.join(FOLDED_TEMPLATE_DIR, 'array_callback_constructors.json'))
        binding = template.bind(constants: constants)
        records = binding.fields.map do |field|
          field.merge('locals'=>binding.local_declarations(field), 'body'=>binding.nodes(field.fetch('body')))
        end
        return records unless continuation
        records.map do |field|
          next field unless %w[vm_array_new vm_array_initialize].include?(field['id'])
          body = field.fetch('body')
          start = body.index { |node| node['op']=='local_set' && node.fetch('arguments',[])==['scratch'] }
          raise Invalid, "#{field['id']} continuation marker changed" unless start
          incremental = field['id']=='vm_array_initialize' ? 1 : 0
          replacement = folded_node(:call, arguments:['vm_array_fill'], children:[
            folded_node(:local_get,arguments:['v']),folded_node(:local_get,arguments:['n']),
            folded_node(:local_get,arguments:['block']),folded_node(:local_get,arguments:['fill']),
            folded_node(:i32_const,arguments:[0]),folded_node(:i32_const,arguments:[0]),
            folded_node(:i32_const,arguments:[incremental])])
          field.merge('body'=>body.take(start)+[replacement])
        end
      end

      def array_callback_constructor_fields(generator, continuation: false)
        records = array_callback_constructor_records(generator, continuation: continuation)
        NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
          'fields'=>records).bind.write_fields
      end

      # Dynamically specialized class allocations used by vm_instance. This is
      # assembled from typed nodes so class IDs and feature presence stay late
      # bound without rewriting WAT text.
      def vm_instance_fields(generator)
        node = ->(op, arguments = [], children = [], bodies = [], results = []) do
          {'op'=>op.to_s,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}
        end
        get = ->(name) { node.call(:local_get,[name]) }
        i32 = ->(value) { node.call(:i32_const,[value]) }
        i64 = ->(value) { node.call(:i64_const,[value]) }
        expr = ->(op,*children) { node.call(op,[],children) }
        call = ->(name,*children) { node.call(:call,[name],children) }
        store32 = ->(offset,base,value) { node.call(:i32_store,[offset,4],[base,value]) }
        if_node = ->(condition,body) { node.call(:if,[],[condition],[body]) }
        returned_pointer = -> { node.call(:return,[],[expr.call(:i64_extend_i32_u,get.call('p'))]) }
        branches=[]
        classes=generator.instance_variable_get(:@snapshot).fetch('classes')
        if classes.key?('Range')
          range_class=generator.range_class
          range_value=call.call('vm_range_new',i64.call(0),i64.call(0),i32.call(0))
          range_body=[node.call(:local_set,['p'],[expr.call(:i32_wrap_i64,range_value)]),
            store32.call(8,get.call('p'),get.call('class')),store32.call(52,get.call('p'),i32.call(0)),
            store32.call(4,get.call('p'),i32.call(0)),returned_pointer.call]
          branches << if_node.call(call.call('vm_class_descendant',get.call('class'),i32.call(range_class)),range_body)
        end
        array_value=call.call('new_array',i32.call(0))
        array_body=[node.call(:local_set,['p'],[expr.call(:i32_wrap_i64,array_value)]),
          store32.call(8,get.call('p'),get.call('class')),returned_pointer.call]
        branches << if_node.call(call.call('vm_class_descendant',get.call('class'),i32.call(generator.array_class)),array_body)
        if classes.key?('Mutex')
          mutex_value=call.call('vm_native_mutex')
          mutex_body=[node.call(:local_set,['p'],[expr.call(:i32_wrap_i64,mutex_value)]),
            store32.call(8,get.call('p'),get.call('class')),returned_pointer.call]
          branches << if_node.call(call.call('vm_class_descendant',get.call('class'),i32.call(generator.cid('Mutex'))),mutex_body)
        end
        default=[node.call(:local_set,['p'],[call.call('alloc',i32.call(generator.instance_payload_plus_header))]),
          call.call('init_header',get.call('p'),i32.call(4),i32.call(generator.instance_payload)),
          store32.call(8,get.call('p'),get.call('class')),store32.call(24,get.call('p'),i32.call(65_535)),
          node.call(:memory_fill,[],[expr.call(:i32_add,get.call('p'),i32.call(32)),i32.call(0),i32.call(generator.instance_payload)]),
          expr.call(:i64_extend_i32_u,get.call('p'))]
        fields=[{'kind'=>'function','id'=>'vm_instance','params'=>[['class','i32']],
          'results'=>['i64'],'locals'=>[['p','i32']],'exports'=>[],
          'body'=>branches+default}]
        NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
          'fields'=>fields).bind.write_fields
      end

      # ARRAY runtime lowering helpers, authored as folded native IR records.
      def array_runtime_lowering_records
        node=->(op,args=[],children=[],bodies=[],results=[]){{'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>results}}
        get=->(name){node.call(:local_get,[name])}
        c32=->(value){node.call(:i32_const,[value])}
        c64=->(value){node.call(:i64_const,[value])}
        expr=->(op,*children){node.call(op,[],children)}
        call=->(name,*children){node.call(:call,[name],children)}
        set=->(name,value){node.call(:local_set,[name],[value])}
        load32=->(address,offset=0){node.call(:i32_load,[offset,4],[address])}
        load64=->(address,offset=0){node.call(:i64_load,[offset,8],[address])}
        if_node=->(condition,then_body,else_body=nil){node.call(:if,[],[condition],else_body ? [then_body,else_body] : [then_body])}
        copy_loop=->(label){
          increment=set.call('i',expr.call(:i32_add,get.call('i'),c32.call(1)))
          break_if=node.call(:br_if,['done'],[expr.call(:i32_ge_u,get.call('i'),get.call('n'))])
          source_address=expr.call(:i32_add,
            load32.call(get.call('p'),40),
            expr.call(:i32_mul,
              label=='copy' ? expr.call(:i32_add,get.call('start'),get.call('i')) : get.call('i'),c32.call(8)))
          push=node.call(:drop,[],[call.call('app_array_push',get.call(label=='copy' ? 'out' : 'a'),load64.call(source_address))])
          loop=node.call(:loop,[label],[],[[break_if,push,increment,node.call(:br,[label])]])
          node.call(:block,['done'],[],[[loop]])
        }
        slice_function={'kind'=>'function','id'=>'app_array_slice_copy',
          'params'=>[['a','i64'],['start','i32'],['post','i32']],
          'results'=>['i64'],'locals'=>[['p','i32'],['n','i32'],['i','i32'],['out','i64']],
          'exports'=>[],'body'=>[
            set.call('p',call.call('app_collection_ptr',get.call('a'),c32.call(2))),
            set.call('n',load32.call(get.call('p'),32)),
            if_node.call(expr.call(:i32_lt_u,get.call('n'),expr.call(:i32_add,get.call('start'),get.call('post'))),
              [set.call('n',c32.call(0))],
              [set.call('n',expr.call(:i32_sub,expr.call(:i32_sub,get.call('n'),get.call('start')),get.call('post')))]),
            set.call('out',call.call('app_array_new',get.call('n'))),copy_loop.call('copy'),get.call('out')]}
        concat_function={'kind'=>'function','id'=>'app_array_concat_copy',
          'params'=>[['a','i64'],['rhs','i64']],
          'results'=>['i64'],'locals'=>[['copy','i64'],['p','i32'],['n','i32'],['i','i32']],
          'exports'=>[],'body'=>[
            set.call('copy',call.call('app_array_slice_copy',get.call('rhs'),c32.call(0),c32.call(0))),
            set.call('p',call.call('app_collection_ptr',get.call('copy'),c32.call(2))),
            set.call('n',load32.call(get.call('p'),32)),copy_loop.call('append'),get.call('a')]}
        tagged_index=expr.call(:i64_or,expr.call(:i64_shl,
          expr.call(:i64_extend_i32_u,get.call('index')),c64.call(3)),c64.call(1))
        post_function={'kind'=>'function','id'=>'app_array_post_get',
          'params'=>[['a','i64'],['pre','i32'],['post','i32'],['offset','i32']],
          'results'=>['i64'],'locals'=>[['n','i32'],['index','i32']],
          'exports'=>[],'body'=>[
            set.call('n',load32.call(call.call('app_collection_ptr',get.call('a'),c32.call(2)),32)),
            set.call('index',expr.call(:i32_add,get.call('pre'),get.call('offset'))),
            if_node.call(expr.call(:i32_ge_u,get.call('n'),expr.call(:i32_add,get.call('pre'),get.call('post'))),
              [set.call('index',expr.call(:i32_add,expr.call(:i32_sub,get.call('n'),get.call('post')),get.call('offset')))]),
            call.call('app_array_get',get.call('a'),tagged_index)]}
        [slice_function,concat_function,post_function]
      end

      def array_runtime_lowering_fields
        fields=array_runtime_lowering_records
        NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
          'fields'=>fields).bind.write_fields
      end

      # Typed implementations of the scratch lifecycle helpers. Dynamic IDs
      # are data bindings in records, never interpolated into WAT text.
      def array_callback_scratch_fields(generator, ids:)
        ids = ids.map(&:to_i)
        return '' if ids.empty?
        fields = ids.flat_map do |id|
          [
            {'kind'=>'global','id'=>"array_callback_record_#{id}",'type'=>'i32','mutable'=>true,'value'=>0,'exports'=>[]},
            {'kind'=>'global','id'=>"array_callback_env_ref_#{id}",'type'=>'i64','mutable'=>true,'value'=>0,'exports'=>[]},
            array_callback_env_record(generator,id)
          ]
        end
        fields << array_callback_record_activation_record(generator,ids)
        fields << array_callback_release_record
        NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
          'fields'=>fields).bind.write_fields
      end

      def array_callback_env_record(generator,id)
        get=->(name){folded_node(:local_get,arguments:[name])}
        c32=->(value){folded_node(:i32_const,arguments:[value])}
        c64=->(value){folded_node(:i64_const,arguments:[value])}
        op=->(name,*children){folded_node(name,children:children)}
        call=->(name,*children){folded_node(:call,arguments:[name],children:children)}
        set=->(name,value){folded_node(:local_set,arguments:[name],children:[value])}
        gset=->(name,value){folded_node(:global_set,arguments:[name],children:[value])}
        load32=->(base,offset=0){folded_node(:i32_load,arguments:[offset,4],children:[base])}
        store64=->(base,value,offset){folded_node(:i64_store,arguments:[offset,8],children:[base,value])}
        store32=->(base,value,offset){folded_node(:i32_store,arguments:[offset,4],children:[base,value])}
        env_name="array_callback_env_ref_#{id}"
        body=[
          folded_node(:if,children:[op.call(:i64_ne,get.call('parent'),c64.call(0))],bodies:[[
            folded_node(:drop,children:[call.call('capture_validate_object',get.call('parent'),c32.call(CaptureLayout::ENV_KIND))])
          ]]),
          set.call('env',folded_node(:global_get,arguments:[env_name])),
          folded_node(:if,children:[op.call(:i64_eqz,get.call('env'))],bodies:[
            [set.call('env',call.call('capture_new_env',get.call('parent'),c32.call(id),c32.call(0))),gset.call(env_name,get.call('env'))],
            [set.call('p',call.call('capture_validate_object',get.call('env'),c32.call(CaptureLayout::ENV_KIND))),
             folded_node(:if,children:[op.call(:i32_ne,load32.call(get.call('p'),4),c32.call(CaptureLayout::CLOSED_FLAG))],bodies:[[folded_node(:unreachable)]]),
             store32.call(get.call('p'),c32.call(0),4),store64.call(get.call('p'),get.call('parent'),CaptureLayout::ENV_PARENT),
             gset.call('capture_open_env_count',op.call(:i32_add,folded_node(:global_get,arguments:['capture_open_env_count']),c32.call(1))),
             gset.call('capture_last_env',get.call('env'))]
          ]),
          get.call('env')
        ]
        {'kind'=>'function','id'=>"array_callback_env_#{id}",'params'=>[['parent','i64']],
          'locals'=>[['env','i64'],['p','i32']],'results'=>['i64'],'exports'=>[],'body'=>body}
      end

      def array_callback_record_activation_record(generator,ids)
        get=->(name){folded_node(:local_get,arguments:[name])}
        c32=->(value){folded_node(:i32_const,arguments:[value])}
        c64=->(value){folded_node(:i64_const,arguments:[value])}
        op=->(name,*children){folded_node(name,children:children)}
        call=->(name,*children){folded_node(:call,arguments:[name],children:children)}
        set=->(name,value){folded_node(:local_set,arguments:[name],children:[value])}
        gset=->(name,value){folded_node(:global_set,arguments:[name],children:[value])}
        load32=->(offset){folded_node(:i32_load,arguments:[offset,4],children:[get.call('p')])}
        store32=->(value,offset){folded_node(:i32_store,arguments:[offset,4],children:[get.call('p'),value])}
        store64=->(value,offset){folded_node(:i64_store,arguments:[offset,8],children:[get.call('p'),value])}
        conditions=ids.map{|id|op.call(:i32_eq,get.call('code'),c32.call(id))}
        condition=conditions.reduce{|left,right|op.call(:i32_or,left,right)}
        selections=ids.map do |id|
          p_name="array_callback_record_#{id}"
          folded_node(:if,children:[op.call(:i32_eq,get.call('code'),c32.call(id))],bodies:[[
            set.call('p',folded_node(:global_get,arguments:[p_name])),
            folded_node(:if,children:[op.call(:i32_eqz,get.call('p'))],bodies:[[
              set.call('p',call.call('alloc',c32.call(generator.activation_record_bytes))),
              gset.call(p_name,get.call('p')),
              gset.call('activation_record_count',op.call(:i32_add,folded_node(:global_get,arguments:['activation_record_count']),c32.call(1)))
            ]])
          ]])
        end
        body=[
          folded_node(:if,children:[op.call(:i64_eqz,get.call('id'))],bodies:[[folded_node(:unreachable)]]),
          folded_node(:if,children:[op.call(:i32_eqz,condition)],bodies:[[
            call.call('record_activation',get.call('id'),get.call('kind'),get.call('parent'),get.call('owner'),get.call('code'),get.call('self')),
            folded_node(:return)
          ]]),
          *selections,
          folded_node(:if,children:[op.call(:i32_or,op.call(:i32_eqz,get.call('p')),op.call(:i32_eq,load32.call(12),c32.call(1)))],bodies:[[folded_node(:unreachable)]]),
          folded_node(:memory_fill,children:[get.call('p'),c32.call(0),c32.call(generator.activation_record_bytes)]),
          store64.call(get.call('id'),0),store32.call(get.call('kind'),8),store32.call(c32.call(1),12),
          store64.call(get.call('parent'),16),store64.call(get.call('owner'),24),store32.call(get.call('code'),32),store64.call(get.call('self'),40),
          store32.call(folded_node(:global_get,arguments:['activation_records']),48),
          gset.call('activation_records',get.call('p'))
        ]
        {'kind'=>'function','id'=>'record_array_callback_activation',
          'params'=>%w[id kind parent owner code self].zip(%w[i64 i32 i64 i64 i32 i64]),
          'locals'=>[['p','i32']],'results'=>[],'exports'=>[],'body'=>body}
      end

      def array_callback_release_record
        get=->(name){folded_node(:local_get,arguments:[name])}
        c32=->(value){folded_node(:i32_const,arguments:[value])}
        c64=->(value){folded_node(:i64_const,arguments:[value])}
        op=->(name,*children){folded_node(name,children:children)}
        set=->(name,value){folded_node(:local_set,arguments:[name],children:[value])}
        gset=->(name,value){folded_node(:global_set,arguments:[name],children:[value])}
        load32=->(offset){folded_node(:i32_load,arguments:[offset,4],children:[get.call('p')])}
        load64=->(offset){folded_node(:i64_load,arguments:[offset,8],children:[get.call('p')])}
        body=[
          set.call('p',folded_node(:global_get,arguments:['activation_records'])),
          folded_node(:if,children:[op.call(:i32_or,op.call(:i32_eqz,get.call('p')),op.call(:i64_ne,load64.call(0),get.call('id')))],bodies:[[folded_node(:unreachable)]]),
          folded_node(:if,children:[op.call(:i32_ne,load32.call(12),c32.call(0))],bodies:[[folded_node(:unreachable)]]),
          gset.call('activation_records',load32.call(48))
        ]
        {'kind'=>'function','id'=>'release_array_callback_record','params'=>[['id','i64']],
          'locals'=>[['p','i32']],'results'=>[],'exports'=>[],'body'=>body}
      end

      def write_function(function)
        raise Invalid, 'expected a typed collection function' unless function.instance_of?(Function)
        record = function.record
        entry = {'id'=>record.fetch(:id), 'params'=>record.fetch(:params).map(&:to_s),
          'results'=>record.fetch(:results).map(&:to_s), 'locals'=>record.fetch(:locals).map(&:to_s),
          'body'=>JSON.parse(JSON.generate(record.fetch(:body))), 'origin'=>JSON.parse(JSON.generate(record.fetch(:origin)))}
        recipe = {'schema'=>'chiburu.native-template-ir', 'version'=>1,
          'functions'=>[entry], 'globals'=>[], 'memories'=>[], 'exports'=>{}}
        NativeTemplateIR::Template.new(recipe).write_fields(include_memories: false)
      end

      def array_scalar_join_wrapper
        get = ->(name) { folded_node(:local_get, arguments: [name]) }
        set = ->(name, value) { folded_node(:local_set, arguments: [name], children: [value]) }
        c32 = ->(n) { folded_node(:i32_const, arguments: [n]) }
        c64 = ->(n) { folded_node(:i64_const, arguments: [n]) }
        op = ->(name, *children) { folded_node(name, children: children) }
        call = ->(name, *children) { folded_node(:call, arguments: [name], children: children) }
        mem = ->(name, base, offset = 0) { folded_node(name, arguments: [offset, name.to_s.start_with?('i64') ? 8 : 4], children: [get.call(base)]) }
        value = call.call('index_get', get.call('a'),
          op.call(:i64_or, op.call(:i64_shl, op.call(:i64_extend_i32_u, get.call('i')), c64.call(3)), c64.call(1)))
        converted = folded_node(:if, children:[op.call(:i64_eq,
          op.call(:i64_and, get.call('v'), c64.call(7)), c64.call(1))], bodies:[
          [set.call('v',call.call('app_integer_to_s',get.call('v')))],
          [folded_node(:if,children:[op.call(:i64_eqz,get.call('v'))],bodies:[
            [set.call('v',call.call('string_copy',c32.call(0),c32.call(0)))]])]
        ])
        body = [
          set.call('n', mem.call(:i32_load,'a',32)),
          set.call('copy',call.call('new_array',get.call('n'))),
          folded_node(:block,arguments:['done'],bodies:[[
            folded_node(:loop,arguments:['loop'],bodies:[[
              folded_node(:br_if,arguments:['done'],children:[op.call(:i32_ge_u,get.call('i'),get.call('n'))]),
              set.call('v',value), converted,
              folded_node(:i64_store,arguments:[0,8],children:[
                op.call(:i32_add, mem.call(:i32_load,'copy',40),
                  op.call(:i32_mul,get.call('i'),c32.call(8))), get.call('v')]),
              set.call('i',op.call(:i32_add,get.call('i'),c32.call(1))),
              folded_node(:br,arguments:['loop'])
            ]])
          ]]),
          call.call('web_string_array_join',get.call('copy'),get.call('sep'))
        ]
        template = NativeFoldedRecipeIR::Template.new('schema'=>'chiburu.native-folded-ir','version'=>1,
          'fields'=>[{'kind'=>'function','id'=>'web_array_join','params'=>[['a','i64'],['sep','i64']],
            'locals'=>[['n','i32'],['i','i32'],['copy','i64'],['v','i64']], 'results'=>['i64'],'body'=>body}])
        template.bind.functions.first
      end

      alias load_folded_template load_template
      alias write_folded_template write_template

      # This used to be interpolated as a WAT string into vm_key_equal. It is
      # now a semantic instruction tree that exits the enclosing $done block.
      def array_completion_runtime_functions(generator, records: false)
        symbols = generator.instance_variable_get(:@runtime_symbol_ids) || generator.instance_variable_get(:@symbol_ids)
        ids = generator.instance_variable_get(:@symbol_ids)
        snapshot = generator.instance_variable_get(:@snapshot)
        completion_addresses = generator.instance_variable_get(:@completion_text_addresses) || []
        generator.instance_variable_set(:@completion_text_addresses, completion_addresses)
        text_map = ChiburuPrototype::ArrayCompletionRuntime::TEXTS
        allocate_text = lambda do |name, track: true|
          text = text_map.fetch(name)
          address = generator.blob(text.b)
          completion_addresses << address if track
          [address, text.bytesize]
        end
        texts = {}
        # Match source placeholder traversal, including the repeated empty text.
        texts[:text_empty] = allocate_text.call('empty')
        texts[:text_true] = allocate_text.call('true')
        texts[:text_false] = allocate_text.call('false')
        texts[:text_object] = allocate_text.call('object')
        range_table = generator.utf8_inspect_range_table
        labels = ids.filter_map do |name, id|
          label = SymbolLabels.text(name)
          next if label == name || label == name.dup.force_encoding(Encoding::UTF_8).inspect
          address = generator.blob(label.b)
          completion_addresses << address
          {tagged: (id << 3) | 3, address: address, length: label.bytesize}
        end
        texts[:text_nil] = allocate_text.call('nil')
        reflection_table = nil
        symbol_entries = []
        if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES', '0') == '1'
          count = (symbols.values.max || -1) + 1
          rows = Array.new(count) { [0, 0] }
          symbols.each do |name, id|
            text = name.to_sym.inspect.b
            rows[id] = [generator.blob(text), text.bytesize]
          end
          reflection_table = {address: generator.blob(rows.flatten.pack('V*')), count: count}
        else
          symbols.each do |name, id|
            text = name.to_sym.inspect.b
            symbol_entries << {tagged: (id << 3) | 3, address: generator.blob(text), length: text.bytesize}
          end
        end
        %i[text_array_cycle text_hash_cycle text_array_open text_hash_open text_comma_space
          text_colon_space text_arrow text_array_close text_hash_close].each do |key|
          text_name = key.to_s.delete_prefix('text_')
          texts[key] = allocate_text.call(text_name)
        end
        texts[:text_empty_second] = allocate_text.call('empty')
        texts[:text_empty_third] = allocate_text.call('empty')
        constants = {
          argument_error_class: generator.argument_error_class, eql_symbol: ids.fetch('eql?'),
          frozen_error_class: generator.frozen_error_class, hash_setter_symbol: ids.fetch('[]='),
          hash_symbol: ids.fetch('hash'), hash_to_int_symbol: ids.fetch('__to_int'),
          index_error_class: generator.index_error_class, inspect_symbol: ids.fetch('inspect'),
          name_count: generator.name_count, name_table: generator.name_table,
          range_class: generator.range_class, to_a_symbol: ids.fetch('to_a'),
          to_s_symbol: ids.fetch('to_s'), type_error_class: generator.type_error_class,
          utf8_inspect_range_count: generator.utf8_inspect_range_count,
          utf8_inspect_range_table: range_table
        }
        constant_ids = (snapshot.fetch('classes').keys + snapshot.fetch('scalar_constants', {}).keys).uniq.filter_map { |name| ids[name] }
        sequences = array_completion_sequences(bindings: constants, constant_ids: constant_ids, texts: texts,
          symbols: symbol_entries, hash_label_exceptions: labels,
          float_index_available: generator.instance_variable_get(:@active_ireps).any? { |r| r['pool'].any? { |p| p.key?('float_bits') } },
          scalar_float_available: generator.float_text_needed?, reflection_table: reflection_table).last
        sequences[:numeric_repeat_join] = generator.numeric_repeat_only? ? [] : array_numeric_repeat_join_sequence
        binding = load_template('array_completion_runtime').bind(constants: constants, sequences: sequences)
        if records
          return binding.fields.map do |field|
            if field['kind']=='function'
              field.merge('locals'=>binding.local_declarations(field), 'body'=>binding.nodes(field.fetch('body')))
            else
              field
            end
          end
        end
        functions = binding.functions
        if generator.instance_variable_get(:@enum_continuation)
          functions = functions.map { |function| function.id == 'vm_hash' ? enum_continuation_vm_hash : function }
        end
        functions
      end

      def array_completion_runtime_records(generator)
        array_completion_runtime_functions(generator, records: true)
      end

      # Keep enum continuation's hash walk as a structural function replacement.
      # The legacy rewrite discarded the ordinary body after the callback point.
      def enum_continuation_vm_hash
        ins = ->(op, *args) { Instruction.new(op, arguments: args) }
        ref = ->(name) { Ref.new(:function, name) }
        body = [
          ins.call(:local_get,0), ins.call(:call,ref.call('vm_kind')), ins.call(:i32_const,2), ins.call(:i32_eq),
          ins.call(:local_get,0), ins.call(:call,ref.call('vm_kind')), ins.call(:i32_const,3), ins.call(:i32_eq), ins.call(:i32_or),
          Instruction.new(:if,bodies:[[
            ins.call(:local_get,0),ins.call(:local_get,1),ins.call(:i32_const,0),ins.call(:call,ref.call('vm_hash_collection')),ins.call(:return)
          ]]),
          ins.call(:i32_const,0), ins.call(:local_get,5), ins.call(:i64_const,1152921504606846975), ins.call(:i64_and),
          ins.call(:i64_const,3),ins.call(:i64_shl),ins.call(:i64_const,1),ins.call(:i64_or),ins.call(:i64_const,0)
        ]
        Function.new(id:'vm_hash',params:%i[i64 i32],results:%i[i32 i64 i64],
          locals:%i[i32 i32 i32 i64 i64 i64 i32 i64 i32 i64],body:body)
      end

      def array_completion_runtime_fields(generator)
        records = array_completion_runtime_records(generator)
        require_relative 'string_numeric_native_ir' unless defined?(ChiburuPrototype::StringNumericNativeIR)
        records = ChiburuPrototype::StringNumericNativeIR.transform_string_data_records(records)
        records = transform_default_object_text_records(records)
        if generator.instance_variable_get(:@enum_continuation)
          hash = records.find { |field| field['id']=='vm_hash' }
          first=hash.fetch('body').index do |node|
            node['op']=='if' && node.dig('children',0,'op')=='i32_eq' &&
              node.dig('children',0,'children',0,'arguments')==['kind'] &&
              node.dig('children',0,'children',1,'arguments')==[2]
          end
          raise Invalid,'native hash collection branch missing' unless first
          hash['body'] = hash.fetch('body').take(first)+enum_continuation_vm_hash_records
        end
        ChiburuPrototype::StringNumericNativeIR.write_folded_records(records)
      end

      def transform_default_object_text_records(records)
        records.map do |field|
          next field unless field['id']=='vm_inspect_body'
          body=field.fetch('body')
          marker=body.index do |node|
            node['op']=='local_set' && node.fetch('arguments',[])==['kind'] &&
              node.fetch('children',[]).any?{|child|child['op']=='call' && child.fetch('arguments',[])==['vm_kind']}
          end
          raise Invalid,'vm_inspect_body kind binding marker missing' unless marker
          guard=folded_node(:if,children:[folded_node(:i32_eq,children:[
            folded_node(:local_get,arguments:['kind']),folded_node(:i32_const,arguments:[11])])],bodies:[[
              folded_node(:return,children:[folded_node(:i32_const,arguments:[0]),
                folded_node(:call,arguments:['vm_object_default_text'],children:[folded_node(:local_get,arguments:['v'])]),
                folded_node(:i64_const,arguments:[0])])
            ]])
          field.merge('body'=>body.dup.insert(marker+1,guard))
        end
      end

      def enum_continuation_vm_hash_records
        node = ->(op, arguments = []) { {'op'=>op.to_s,'arguments'=>arguments,'children'=>[],'bodies'=>[]} }
        body = [node.call(:local_get,['kind']),node.call(:i32_const,[2]),node.call(:i32_eq),
          node.call(:local_get,['kind']),node.call(:i32_const,[3]),node.call(:i32_eq),node.call(:i32_or),
          {'op'=>'if','arguments'=>[],'children'=>[],'bodies'=>[[node.call(:local_get,['v']),node.call(:local_get,['path']),
            node.call(:i32_const,[0]),node.call(:call,['vm_hash_collection']),node.call(:return)]]},
          node.call(:i32_const,[0]),node.call(:local_get,['hash']),node.call(:i64_const,[1152921504606846975]),node.call(:i64_and),
          node.call(:i64_const,[3]),node.call(:i64_shl),node.call(:i64_const,[1]),node.call(:i64_or),node.call(:i64_const,[0])]
        body
      end

      def array_numeric_repeat_join_sequence
        condition = folded_node(:i32_eq, children:[
          folded_node(:call, arguments:['vm_kind'], children:[folded_node(:local_get, arguments:['arg'])]),
          folded_node(:i32_const, arguments:[1])])
        joined = folded_node(:call, arguments:['vm_join'], children:[
          folded_node(:local_get, arguments:['self']), folded_node(:local_get, arguments:['arg']),
          folded_node(:i32_const, arguments:[0])])
        [folded_node(:if, children:[condition], bodies:[[folded_node(:return, children:[joined])]])]
      end

      def symbol_eql_shortcut_sequence
        local = ->(op, name) { folded_node(op, arguments: [name]) }
        constant = ->(type, value) { folded_node("#{type}_const", arguments: [value]) }
        expression = ->(op, *children) { folded_node(op, children: children) }
        condition = expression.call(:i32_and,
          local.call(:local_get, 'eql'),
          expression.call(:i64_eq,
            expression.call(:i64_and, local.call(:local_get, 'x'), constant.call(:i64, 7)),
            constant.call(:i64, 3)))
        action = folded_node(:local_set, arguments: ['v'], children: [constant.call(:i64, 2)])
        [folded_node(:if, children: [condition], bodies: [[action, folded_node(:br, arguments: ['done'])]])].freeze
      end

      def array_completion_sequences(bindings:, constant_ids:, texts:, symbols:, hash_label_exceptions: [],
        float_index_available: false, scalar_float_available: false, reflection_table: nil)
        sequences = {}
        sequences[:quote_escapes] = {7=>97,8=>98,9=>116,10=>110,11=>118,12=>102,13=>114,27=>101,34=>34,92=>92}.map do |source, escaped|
          folded_node(:if, children:[folded_node(:i32_eq, children:[folded_node(:local_get,arguments:['x']), folded_node(:i32_const,arguments:[source])])],
            bodies:[[folded_node(:local_set,arguments:['esc'],children:[folded_node(:i32_const,arguments:[escaped])])]])
        end
        sequences[:constant_defined] = constant_ids.map do |id|
          folded_node(:if, children:[folded_node(:i32_eq,children:[folded_node(:local_get,arguments:['id']),folded_node(:i32_const,arguments:[id])])],
            bodies:[[folded_node(:return,children:[folded_node(:i32_const,arguments:[1])])]])
        end
        float_condition = folded_node(:i32_eq,children:[
          folded_node(:call,arguments:['vm_kind'],children:[folded_node(:local_get,arguments:['v'])]),
          folded_node(:i32_const,arguments:[12])])
        float_value = folded_node(:i64_trunc_sat_f64_s,children:[
          folded_node(:f64_load,arguments:[32,8],children:[
            folded_node(:i32_wrap_i64,children:[folded_node(:local_get,arguments:['v'])])])])
        scalar_value = folded_node(:call,arguments:['vm_float_bits_text'],children:[
          folded_node(:i64_load,arguments:[32,8],children:[
            folded_node(:i32_wrap_i64,children:[folded_node(:local_get,arguments:['v'])])])])
        sequences[:float_index] = if float_index_available
          [folded_node(:if,children:[float_condition],bodies:[[folded_node(:return,children:[float_value])]])]
        else
          []
        end
        sequences[:scalar_float_text] = if scalar_float_available
          [folded_node(:if,children:[float_condition],bodies:[[folded_node(:return,children:[scalar_value])]])]
        else
          []
        end
        sequences[:symbol_hash_label_exceptions] = hash_label_exceptions.map do |entry|
          symbol_return_sequence(entry.fetch(:tagged), entry.fetch(:address), entry.fetch(:length), status_tuple: false)
        end
        sequences[:symbol_inspect_text] = if reflection_table
          [symbol_inspect_table_sequence(reflection_table.fetch(:address),reflection_table.fetch(:count))]
        else
          symbols.map do |entry|
            symbol_return_sequence(entry.fetch(:tagged), entry.fetch(:address), entry.fetch(:length), status_tuple: true)
          end
        end
        text_names = %i[text_array_close text_array_cycle text_array_open text_arrow text_colon_space
          text_comma_space text_empty text_false text_hash_close text_hash_cycle text_hash_open
          text_nil text_object text_true]
        text_names.each do |name|
          address, length = texts.fetch(name) { texts.fetch(name.to_s) }
          sequences[name] = [folded_node(:call, arguments:['vm_text'], children:[folded_node(:i32_const,arguments:[address]),folded_node(:i32_const,arguments:[length])])]
        end
        if texts.key?(:text_empty_second) || texts.key?('text_empty_second')
          address, length = texts.fetch(:text_empty_second) { texts.fetch('text_empty_second') }
          sequences[:text_empty_second] = [folded_node(:call, arguments:['vm_text'], children:[folded_node(:i32_const,arguments:[address]),folded_node(:i32_const,arguments:[length])])]
        end
        if texts.key?(:text_empty_third) || texts.key?('text_empty_third')
          address, length = texts.fetch(:text_empty_third) { texts.fetch('text_empty_third') }
          sequences[:text_empty_third] = [folded_node(:call, arguments:['vm_text'], children:[folded_node(:i32_const,arguments:[address]),folded_node(:i32_const,arguments:[length])])]
        end
        sequences[:numeric_repeat_join] = []
        required_bindings = %i[argument_error_class eql_symbol frozen_error_class hash_setter_symbol hash_symbol
          hash_to_int_symbol index_error_class inspect_symbol name_count name_table range_class to_a_symbol
          to_s_symbol type_error_class utf8_inspect_range_count utf8_inspect_range_table]
        missing = required_bindings.reject { |key| bindings.key?(key) || bindings.key?(key.to_s) }
        raise Invalid, "missing array completion scalar bindings: #{missing.join(', ')}" unless missing.empty?
        [bindings, sequences]
      end

      def symbol_return_sequence(tagged, address, length, status_tuple:)
        text_call = folded_node(:call, arguments:['vm_text'], children:[folded_node(:i32_const,arguments:[address]),folded_node(:i32_const,arguments:[length])])
        result = status_tuple ? [folded_node(:i32_const,arguments:[0]),text_call,folded_node(:i64_const,arguments:[0])] : [text_call]
        folded_node(:if, children:[folded_node(:i64_eq,children:[folded_node(:local_get,arguments:['v']),folded_node(:i64_const,arguments:[tagged])])],
          bodies:[[folded_node(:return,children:result)]])
      end

      def symbol_inspect_table_sequence(address, count)
        get_v = folded_node(:local_get,arguments:['v'])
        tag = folded_node(:i64_and,children:[get_v,folded_node(:i64_const,arguments:[7])])
        is_symbol = folded_node(:i64_eq,children:[tag,folded_node(:i64_const,arguments:[3])])
        index = folded_node(:i64_shr_u,children:[get_v,folded_node(:i64_const,arguments:[3])])
        in_bounds = folded_node(:i64_lt_u,children:[index,folded_node(:i64_const,arguments:[count])])
        condition = folded_node(:i32_and,children:[is_symbol,in_bounds])
        table_index = folded_node(:i32_wrap_i64,children:[index])
        ptr = folded_node(:i32_add,children:[folded_node(:i32_const,arguments:[address]),
          folded_node(:i32_mul,children:[table_index,folded_node(:i32_const,arguments:[8])])])
        set_ptr = folded_node(:local_set,arguments:['p'],children:[ptr])
        table_entry = folded_node(:local_get,arguments:['p'])
        has_text = folded_node(:i32_load,arguments:[0,4],children:[table_entry])
        text_address = folded_node(:i32_load,arguments:[0,4],children:[folded_node(:local_get,arguments:['p'])])
        text_length = folded_node(:i32_load,arguments:[4,4],children:[folded_node(:local_get,arguments:['p'])])
        text_call = folded_node(:call,arguments:['vm_text'],children:[text_address,text_length])
        return_text = folded_node(:return,children:[folded_node(:i32_const,arguments:[0]),text_call,folded_node(:i64_const,arguments:[0])])
        nested = folded_node(:if,children:[has_text],bodies:[[return_text]])
        folded_node(:if,children:[condition],bodies:[[set_ptr,nested]])
      end

      def folded_node(op, arguments: [], children: [], bodies: [], results: [])
        {'op'=>op.to_s, 'arguments'=>arguments, 'children'=>children,
          'bodies'=>bodies, 'results'=>results}
      end

      # Typed instruction fragments consumed by dynamic collection builders.
      # Local indices are explicit inputs; no textual WAT bindings exist.
      def array_slot_store_sequence(data_local:, index_local:, value_local:)
        mem = Ref.new(:memory, 'linear_memory')
        get = ->(index) { Instruction.new(:local_get, arguments: [index]) }
        [get.call(data_local), Instruction.new(:i32_load, arguments: [mem, 40, 4]),
          get.call(index_local), Instruction.new(:i32_const, arguments: [8]),
          Instruction.new(:i32_mul), Instruction.new(:i32_add), get.call(value_local),
          Instruction.new(:i64_store, arguments: [mem, 0, 8])].freeze
      end

      def hash_entry_store_sequence(data_local:, index_local:, key_local:, value_local:)
        mem = Ref.new(:memory, 'linear_memory')
        get = ->(index) { Instruction.new(:local_get, arguments: [index]) }
        entry = [get.call(data_local), Instruction.new(:i32_load, arguments: [mem, 40, 4]),
          get.call(index_local), Instruction.new(:i32_const, arguments: [16]),
          Instruction.new(:i32_mul), Instruction.new(:i32_add)]
        [*entry, get.call(key_local), Instruction.new(:i64_store, arguments: [mem, 0, 8]),
          *entry, Instruction.new(:i32_const, arguments: [8]), Instruction.new(:i32_add),
          get.call(value_local), Instruction.new(:i64_store, arguments: [mem, 0, 8])].freeze
      end

      # Typed instruction fragments consumed by dynamic collection builders.
      # Local indices are explicit inputs; no textual WAT bindings exist.
      def array_slot_store_sequence(data_local:, index_local:, value_local:)
        mem = Ref.new(:memory, 'linear_memory')
        get = ->(index) { Instruction.new(:local_get, arguments: [index]) }
        [get.call(data_local), Instruction.new(:i32_load, arguments: [mem, 40, 4]),
          get.call(index_local), Instruction.new(:i32_const, arguments: [8]),
          Instruction.new(:i32_mul), Instruction.new(:i32_add), get.call(value_local),
          Instruction.new(:i64_store, arguments: [mem, 0, 8])].freeze
      end

      def hash_entry_store_sequence(data_local:, index_local:, key_local:, value_local:)
        mem = Ref.new(:memory, 'linear_memory')
        get = ->(index) { Instruction.new(:local_get, arguments: [index]) }
        entry = [get.call(data_local), Instruction.new(:i32_load, arguments: [mem, 40, 4]),
          get.call(index_local), Instruction.new(:i32_const, arguments: [16]),
          Instruction.new(:i32_mul), Instruction.new(:i32_add)]
        [*entry, get.call(key_local), Instruction.new(:i64_store, arguments: [mem, 0, 8]),
          *entry, Instruction.new(:i32_const, arguments: [8]), Instruction.new(:i32_add),
          get.call(value_local), Instruction.new(:i64_store, arguments: [mem, 0, 8])].freeze
      end

      def array_dynamic_fill
        i32 = ->(op, *args) { Instruction.new(op, arguments: args) }
        i64 = ->(op, *args) { Instruction.new(op, arguments: args) }
        call = ->(id) { Ref.new(:function, id) }
        mem = Ref.new(:memory, 'linear_memory')
        c32 = ->(n) { i32.call(:i32_const, n) }
        c64 = ->(n) { i64.call(:i64_const, n) }
        get = ->(n) { Instruction.new(:local_get, arguments: [n]) }
        set = ->(n, value) { [value, Instruction.new(:local_set, arguments: [n])] }
        load32 = ->(ptr, offset = 0) { [ptr, i32.call(:i32_load, mem, offset, 4)] }
        store32 = ->(ptr, value, offset = 0) { [ptr, value, i32.call(:i32_store, mem, offset, 4)] }
        store64 = ->(ptr, value, offset = 0) { [ptr, value, i64.call(:i64_store, mem, offset, 8)] }
        cond = [get.call(0), c64.call(7), i64.call(:i64_and), c64.call(1), i64.call(:i64_ne)]

        loop_body = [
          *get.call(5), *get.call(2), i32.call(:i32_ge_u),
          Instruction.new(:br_if, arguments: [1]),
          *array_slot_store_sequence(data_local: 4, index_local: 5, value_local: 1),
          *set.call(5, [get.call(5), c32.call(1), i32.call(:i32_add)]),
          Instruction.new(:br, arguments: [0])
        ].flatten(1)
        loop_node = Instruction.new(:loop, bodies: [loop_body])
        block_node = Instruction.new(:block, bodies: [[loop_node]])

        body = [
          *cond,
          Instruction.new(:if, bodies: [[Instruction.new(:unreachable)]], results: []),
          *set.call(2, [get.call(0), c64.call(3), i64.call(:i64_shr_s), Instruction.new(:i32_wrap_i64)]),
          *get.call(2), Instruction.new(:call, arguments: [call.call('app_array_new')]),
          Instruction.new(:local_set, arguments: [3]),
          *get.call(3), c32.call(2), Instruction.new(:call, arguments: [call.call('app_collection_ptr')]),
          Instruction.new(:local_set, arguments: [4]),
          c32.call(0), Instruction.new(:local_set, arguments: [5]),
          block_node,
          *store32.call(get.call(4), get.call(2), 32),
          *get.call(3)
        ]
        Function.new(id: 'app_array_filled', params: %i[i64 i64], results: [:i64],
          locals: %i[i32 i64 i32 i32], body: body.flatten(1),
          origin: {'stage'=>'native_collection_runtime','helper'=>'app_array_filled'})
      end
    end
  end
end
