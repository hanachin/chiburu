# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
require_relative 'native_values'
module ChiburuPrototype
  module NativeValueTemplatesIR
    TEMPLATE=ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(__dir__,'native_ir/folded/native_value_runtime.json'))
    module_function
    def n(op,*children,arguments:[],bodies:[],results:[]) = {'op'=>op.to_s,'arguments'=>arguments,'children'=>children,'bodies'=>bodies,'results'=>results}
    def i32(value) = n(:i32_const,arguments:[value])
    def get(name) = n(:local_get,arguments:[name.to_s])
    def call(name,*children) = n(:call,*children,arguments:[name])
    def guard(condition,*body) = n(:if,condition,bodies:[body])
    def write(constants:,symbol_ids:,targets:,enum_runtime:,custom_descriptors:)
      enum_targets=NativeValues::ENUM_STEP_METHODS.filter_map do |name|
        target=targets[name];next unless target
        guard(n(:i32_and,n(:i32_eq,get(:method),i32(NativeValues::ENUM_METHODS.index(name))),
          n(:i32_eq,call('vm_lookup',call('vm_class',get(:receiver)),i32(symbol_ids.fetch(name))),i32(target))),n(:return,i32(1)))
      end
      stop=enum_runtime ? call('vm_collection_enum_stop',get(:p),n(:i64_load,get(:p),arguments:[32,8]),i32(1)) : call('vm_native_stop')
      names=[]
      names << guard(n(:i32_lt_s,get(:method),i32(0)),n(:return,n(:i32_sub,i32(0),get(:method)))) if custom_descriptors
      names.concat(NativeValues::ENUM_METHODS.each_with_index.map { |name,index| guard(n(:i32_eq,get(:method),i32(index)),n(:return,i32(symbol_ids.fetch(name)))) })
      TEMPLATE.bind(constants:constants,sequences:{array_enum_targets:enum_targets,enum_stop:[stop],enum_names:names}).write_fields
    end
  end
end
