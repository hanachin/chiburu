# frozen_string_literal: true

require_relative 'native_folded_recipe_ir'

module ChiburuPrototype
  module WatAppCallWrapperIR
    TEMPLATE = ModuleIR::NativeFoldedRecipeIR::Template.load(
      File.join(__dir__, 'native_templates/core/app_call_wrapper.json')
    )

    module_function

    def write = TEMPLATE.bind.write_fields
  end
end
