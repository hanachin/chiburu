# frozen_string_literal: true
require_relative 'classref_dispatch_context'
require_relative 'rbs_generic_bindings'

module ChiburuPrototype
  # Normal result of the reviewed generic ClassRef.new arm only. The caller
  # must bind the lifecycle emitter/source audit and current lookup world.
  # Ruby overrides, aliases, special allocators and modules remain unknown.
  class NativeInstanceTypeResult
    def initialize(snapshot, flow:, types:)
      @s = snapshot; @flow = flow
      @lookup = ClassRefDispatchContext.new(snapshot)
      @generic = RbsGenericBindings.new(types, classes: snapshot.fetch('classes'))
    end

    def result(receiver, actuals, instruction, runtime_bound:, block_bound: false)
      return unless runtime_bound == true && receiver&.exact_classrefs? &&
        (%w[SEND SEND0 SSEND SSEND0].include?(instruction['op']) ||
          block_bound == true && %w[SENDB SSENDB].include?(instruction['op']))
      owners = @lookup.possible_lookup_owners(receiver,
        direct_static_new_site: true, strict_host_gate: true, semantic_pins_current: true,
        world_epoch_current: true, owner_refinement_enabled: true)
      return unless owners
      # The generic native arm is reached only in the absence of a saved
      # Ruby/alias lookup winner. A may-owner veto intentionally over-retains.
      return if %w[methods core_methods method_native_aliases aot_lookup_methods].any? do |table|
        @s.fetch(table, {}).keys.any? { |key| key.end_with?('#new') && owners.include?(key.split('#',2).first) }
      end
      return if owners.any? do |owner|
        row = @s['classes'][owner]
        !row || row.fetch('undefined_methods', []).include?('new') || row.fetch('removed_native_methods', []).include?('new') ||
          (row.fetch('native_methods', []).include?('new') && !%w[Class Module Object Kernel BasicObject].include?(owner))
      end
      values = receiver.classrefs.map do |owner|
        row = @s['classes'][owner]
        ancestry = @flow.instance_lookup_owners(owner)
        return unless row && row['module'] != true && ancestry && ancestry.include?('Object')
        return if ancestry.any? do |name|
          base = @s['classes'][name]
          base && base['module'] != true && base['builtin'] == true && !%w[Object BasicObject].include?(name)
        end
        @generic.construct(owner, actuals)
      end
      values.reduce { |left, right| left&.join(right) }
    rescue StandardError, SystemStackError
      nil
    end
  end
end
