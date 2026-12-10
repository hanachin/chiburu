# frozen_string_literal: true
require_relative '../chiburu/lib/fixed_core_call_frames'
module ChiburuWIT
  # Fixed helpers are private direct-call targets, not dispatch roots. The
  # reviewed runtime emits its switch from active instructions only. Keep the
  # definitions/identity table intact and follow each actual fixed edge.
  module FixedHelperDemand
    module_function
    def scope(snapshot, universe)
      frames=ChiburuPrototype::FixedCoreCallFrames
      raise ArgumentError, 'fixed helper runtime changed' unless frames.current?
      records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
      frames.issue(records,universe,snapshot.fetch('core_fixed_definitions',{}))
    end
    def target(scope, record, instruction)
      return unless instruction.key?('core_fixed')
      # preserves_prefix? also accepts the primitive Array read. It must not
      # allow an invalid fixed tag to borrow that unrelated witness.
      raise ArgumentError, 'ambiguous fixed helper instruction' if instruction.key?('core_operation')
      raise ArgumentError, 'unbound fixed helper call' unless scope && scope.preserves_prefix?(record,instruction)
      instruction.fetch('core_fixed').fetch('id')
    end
  end
end
