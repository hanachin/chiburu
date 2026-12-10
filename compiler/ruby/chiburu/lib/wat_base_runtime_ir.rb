# frozen_string_literal: true

require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  module WatBaseRuntimeIR
    ROOT = File.expand_path('native_templates/core', __dir__)
    TEMPLATES = [3, 4].to_h do |schema|
      [schema, ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(ROOT, "value_runtime_v#{schema}.json"))]
    end.freeze

    module_function

    def write_fields(schema_version:, runtime_error_class:, max_heap_bytes: nil, generic_array: false)
      template = TEMPLATES.fetch(schema_version) do
        raise ModuleIR::Invalid, "unsupported value runtime schema #{schema_version}"
      end
      if generic_array
        replacements=ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(__dir__,'native_ir/folded/generic_array_value.json')).document.fetch('fields').to_h{|f|[f['id'],f]}
        template=ModuleIR::NativeFoldedRecipeIR::Template.new(template.document.merge('fields'=>template.document.fetch('fields').map{|f|replacements.fetch(f['id'],f)}))
      end
      require_relative 'string_numeric_native_ir'
      fields=ChiburuPrototype::StringNumericNativeIR.transform_string_data_records(template.document.fetch('fields'),all_functions:true)
      fields=transform_collection_value_records(fields) if generic_array
      if max_heap_bytes
        raise ModuleIR::Invalid,'invalid native heap bound' unless max_heap_bytes.is_a?(Integer) && max_heap_bytes>=1048576 && max_heap_bytes<=0xffffffff
        fields=Marshal.load(Marshal.dump(fields))
        remaining={1048568=>max_heap_bytes-8,1048576=>max_heap_bytes}
        walk=lambda do |nodes|
          nodes.each do |node|
            if node['op']=='i32_const' && remaining.key?(node.fetch('arguments').first)
              node['arguments']=[remaining.delete(node['arguments'].first)]
            end
            walk.call(node.fetch('children',[]));node.fetch('bodies',[]).each{|body|walk.call(body)}
          end
        end
        fields.select{|field|field['id']=='alloc'}.each{|field|walk.call(field.fetch('body',[]))}
        raise ModuleIR::Invalid,'native heap bound sites changed' unless remaining.empty?
      end
      ModuleIR::NativeFoldedRecipeIR::Template.new(template.document.merge('fields'=>fields)).bind(
        constants: { 'runtime_error_class' => runtime_error_class }
      ).write_fields
    end

    def transform_collection_value_records(fields)
      fields=Marshal.load(Marshal.dump(fields))
      require_relative 'native_collection_runtime_ir'
      new_hash=ModuleIR::NativeCollectionRuntimeIR.load_template('generic_hash_runtime').document.fetch('fields').find{|field|field['id']=='new_hash'}
      fields.map! do |field|
        case field['id']
        when 'new_hash'
          new_hash
        when 'hash_get'
          params=field.fetch('params')
          args=params.map{|param| node('local_get',arguments:[param[0]])}
          field.merge('locals'=>[],'body'=>[node('call',*args,arguments:['vm_hash_get'])])
        when 'value_eq'
          field.merge('id'=>'vm_original_value_eq')
        else
          field
        end
      end
      fields
    end

    def value_eq_wrapper_field
      get=->(name){node('local_get',arguments:[name])}
      c32=->(value){node('i32_const',arguments:[value])}
      call=->(name,*args){node('call',*args,arguments:[name])}
      ret=->(expr){node('return',expr)}
      both=->(klass){node('i32_and',node('i32_eq',call.call('vm_kind',get.call('a')),c32.call(klass)),node('i32_eq',call.call('vm_kind',get.call('b')),c32.call(klass)))}
      body=[node('if',both.call(11),bodies:[[ret.call(call.call('vm_class_eq',get.call('a'),get.call('b')))] ]),
        node('if',both.call(3),bodies:[[ret.call(call.call('vm_hash_equal',get.call('a'),get.call('b')))] ]),
        call.call('vm_original_value_eq',get.call('a'),get.call('b'))]
      {'kind'=>'function','id'=>'value_eq','params'=>[['a','i64'],['b','i64']],
        'locals'=>[],'results'=>['i64'],'exports'=>[],'body'=>body}
    end

    def node(op,*children,arguments:[],bodies:[],results:[])
      {'op'=>op,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}
    end
  end
end
