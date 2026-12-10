# frozen_string_literal: true
require_relative 'native_folded_recipe_ir'
module ChiburuPrototype
  # Request Instance allocation shares the ordinary header allocator/ID stream.
  # Layout geometry is compiler-proven; no allocation-site ID is an object ID.
  module AppInstanceRuntime
    VERSION = 'app-instance-runtime-v1'
    HEADER_BYTES = 32
    MAX_PAYLOAD_BYTES = 1_048_536 # existing $alloc max aligned size minus header
    def app_instance_runtime_wat
      @app_instance_runtime_ir ||= ModuleIR::NativeFoldedRecipeIR::Template.load(
        File.join(__dir__,'app_instance_runtime.folded-ir.json')
      )
      @app_instance_runtime_ir.bind.write_fields
    end
  end
end
