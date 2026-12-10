# frozen_string_literal: true
require_relative '../chiburu/lib/native_collection_runtime_ir'
module ChiburuPrototype
  # Add the missing physical-Array copy case before integer-size conversion.
  # No Ruby callback is added or suppressed: Array inputs need no to_ary call.
  # Original recipes and their existing source pins remain intact.
  module ArrayConstructorCopyIR
    module_function
    def node(op,*children,args:[],bodies:[])
      {'op'=>op.to_s,'arguments'=>args,'children'=>children,'bodies'=>bodies,'results'=>[]}
    end
    def get(name) = node(:local_get,args:[name])
    def c32(value) = node(:i32_const,args:[value])
    def call(name,*children) = node(:call,*children,args:[name])
    def copy_case
      source=node(:i64_load,get('args'),args:[0,8])
      length=node(:i32_load,node(:i32_wrap_i64,source),args:[32,4])
      copy=[node(:local_set,call('new_array',length),args:['v']),
        node(:memory_copy,call('vm_array_data',get('v')),call('vm_array_data',source),
          node(:i32_mul,length,c32(8))),
        node(:return,c32(0),get('v'),node(:i64_const,args:[0]))]
      # Nested guards avoid reading argv when argc is zero.
      node(:if,node(:i32_eq,get('argc'),c32(1)),bodies:[[
        node(:if,node(:i32_eq,call('vm_kind',source),c32(2)),bodies:[copy])]])
    end
    module Producer
      def array_callback_constructor_records(generator,continuation:false)
        super.map do |field|
          next field unless field['id']=='vm_array_new'
          field.merge('body'=>[ArrayConstructorCopyIR.copy_case,*field.fetch('body')])
        end
      end
    end
  end
  ModuleIR::NativeCollectionRuntimeIR.singleton_class.prepend(ArrayConstructorCopyIR::Producer)
end
