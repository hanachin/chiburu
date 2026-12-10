# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
module ChiburuPrototype
  module NativeStaticRuntimeIR
    NAMES=%w[vm_collection_parity vm_enumerator_parity vm_entry_ext float_text_runtime base64_kernel binary_integer_kernel binary_float_kernel vm_base64_codec vm_integer_codec vm_format_decimal vm_scalar_parity].freeze
    TEMPLATES=NAMES.to_h { |name| [name,ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(__dir__,'native_ir','folded',name+'.json'))] }.freeze
    module_function
    FLOAT_TEXT={'float_nan_text'=>'NaN','float_negative_infinity_text'=>'-Infinity','float_infinity_text'=>'Infinity','float_negative_zero_text'=>'-0.0','float_zero_text'=>'0.0'}.freeze
    def float_fields
      sequences=FLOAT_TEXT.to_h do |key,text|
        address=yield(text.b)
        [key,[{'op'=>'call','arguments'=>['vm_text'],'children'=>[
          {'op'=>'i32_const','arguments'=>[address]}, {'op'=>'i32_const','arguments'=>[text.bytesize]}]}]]
      end
      TEMPLATES.fetch('float_text_runtime').bind(sequences:sequences).write_fields
    end
    def write(name,constants: {})
      TEMPLATES.fetch(name).bind(constants:constants).write_fields
    end
  end
end
