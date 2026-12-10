# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :resolve_before_float_codec, :resolve_scalar_send!
    def resolve_scalar_send!(record,ins,state)
      if ins['op']=='SEND' && ins['args'][2]==2
        a=ins['args'][0];name=symbol(record,ins['args'][1])
        if %w[__vm_pack_float __vm_unpack_float].include?(name)
          width=common_literal_indices(record,a+1,ins['pc'])
          pack=name=='__vm_pack_float';atoms=state.dig(a,0)&.atoms
          valid=atoms && !atoms.empty? && (pack ? (atoms-[:integer,:float]).empty? : atoms==[:string] && %w[String#unpack String#unpack1].include?(record['aot_codec_method']))
          owners=pack ? %w[Integer Float] : ['String']
          if valid && width&.one? && [4,8].include?(width.first) && owners.none?{|c|instance_method_lookup(c,name)}
            ins['op']=pack ? 'APPPACKFLOAT' : 'APPUNPACKFLOAT';ins['binary_width']=width.first
            @binary_integer_aot=true;@binary_float_aot=true
            if pack;@binary_integer_store_aot=true;@binary_float_store_aot=true
            else;@binary_integer_load_aot=true;@binary_float_load_aot=true
            end
            return
          end
        end
      end
      resolve_before_float_codec(record,ins,state)
    end
    alias_method :prune_before_float_codec, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_float_codec(wat);return wat unless @binary_float_aot
      require_relative 'string_numeric_native_ir' unless defined?(StringNumericNativeIR)
      selected=[]
      selected<<'binary_float_store' if @binary_float_store_aot
      selected<<'binary_float_load' if @binary_float_load_aot
      kernel=StringNumericNativeIR.write_fields('binary_float_kernel', functions: selected)
      adapters=[]
      adapters<<'aot_pack_float' if @binary_float_store_aot
      adapters<<'aot_unpack_float' if @binary_float_load_aot
      adapter=StringNumericNativeIR.folded_function_fields('folded_binary_float_aot_adapters',
        functions: adapters, constants: {float_class: @snapshot['classes'].fetch('Float')['id']})
      wat.insert(wat.rindex(')'),kernel+adapter);wat
    end
  end
end
