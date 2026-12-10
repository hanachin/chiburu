# frozen_string_literal: true
require_relative 'app_native_acceptance_runtime_ir'
require_relative 'closure_values'
module ChiburuPrototype
  # Shared kind2 acceptance records, with the existing activation token stream.
  # No caller/Closure/ProcInvocation retirement and no Outcome consumption here.
  module AppNativeAcceptanceRuntime
    VERSION = 'app-native-acceptance-runtime-v1'
    def app_native_acceptance_runtime_wat
      ModuleIR::AppNativeAcceptanceRuntime.runtime_fields


















































    end
  end
end
