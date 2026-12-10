# frozen_string_literal: true
require_relative 'object_reflection_native_ir'

module ChiburuPrototype
  module VmObjectParity
    # Reflection formatters are built as typed folded instruction fields.
    # Their data-backed strings are allocated here in the same order as the
    # former placeholder builder calls.
    def object_inspect_runtime
      ObjectNativeIR.inspect_runtime_fields(self)
    end

    def object_message_runtime
      ObjectNativeIR.folded_fields(ObjectNativeIR.reflection_message_fields(self))
    end
  end
end
