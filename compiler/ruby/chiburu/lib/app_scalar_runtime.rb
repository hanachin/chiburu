# frozen_string_literal: true
require_relative 'string_numeric_native_ir'; module ChiburuPrototype
  # Small sealed scalar operations, emitted into the shared WAT runtime.
  module AppScalarRuntime
    VERSION = 'app-scalar-runtime-v1'
    INTEGER_DECIMAL_CAPACITY = 20 # sign plus 19 digits covers signed int61
    def app_scalar_runtime_wat
      StringNumericNativeIR.app_scalar_runtime_fields






























    end
  end
end
