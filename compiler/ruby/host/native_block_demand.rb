# frozen_string_literal: true
require_relative '../chiburu/lib/native_block_conversion'
module ChiburuWIT
  # A physical block-kind invariant, independent of receiver/RBS facts.
  # Native sources are nil, fresh Proc, or an already normalized forwarded
  # block. Every reached guest block operand must separately prove nil/Proc.
  module NativeBlockDemand
    C=ChiburuPrototype
    module_function
    def validate!(snapshot)
      raise ArgumentError,'unreviewed physical block sources' unless C::NativeBlockConversion.reviewed? &&
        C::NativeCallFrameEffects.reviewed? && C::NativeCallFrameEffects.unpublished_frame?(snapshot) &&
        C::NativeConstantMutationEffects.runtime_source_identity['supported']
      raise ArgumentError,'unmodeled fixed block source' if snapshot.fetch('ireps').any? do |record|
        record.fetch('instructions').any?{|i|%w[FIXEDCALLB FIXEDSELFB].include?(i['op'])}
      end
      true
    end
    def summary
      {'version'=>'closed-physical-block-demand-v1',
       'declaration_sha256'=>C::NativeBlockConversion::DECLARATION_SHA256,
       'guest_obligation'=>'every reached SENDB/SSENDB operand proves nil/Proc',
       'native_sources'=>C::NativeBlockConversion.declaration.fetch('native_block_sources'),
       'scope'=>'implicit block conversion only; explicit to_proc remains unsupported'}
    end
    def inactive_native_selectors!(proof,finite)
      raise ArgumentError,'physical block demand changed' unless proof.fetch('native_block_demand')==summary
      raise ArgumentError,'explicit conversion is not inactive' if proof.fetch('selector_names').include?('to_proc')
      rows=finite.select{|r|r.fetch('selector_superset_names').include?('to_proc')}
      raise ArgumentError,'unreviewed block conversion edge' unless rows.size<=1 && rows.all? do |row|
        row.values_at('owner','callee','selector_superset_names')==['$vm_send','$vm_send',['to_proc']]
      end
      ['to_proc']
    end
  end
end
