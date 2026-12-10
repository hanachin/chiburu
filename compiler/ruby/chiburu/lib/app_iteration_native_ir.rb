# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
module ChiburuPrototype
  module AppIterationNativeIR
    TEMPLATE=ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(__dir__,'native_ir','folded','app_iteration_runtime.json'))
    module_function
    def write = TEMPLATE.bind.write_fields
  end
end

module ChiburuPrototype
  module ArrayInitializeRuntimeNativeIR
    TEMPLATE=ModuleIR::NativeFoldedRecipeIR::Template.load(File.join(__dir__,'native_ir','folded','array_initialize_aot_runtime.json'))
    module_function
    def write = TEMPLATE.bind.write_fields
  end
end
