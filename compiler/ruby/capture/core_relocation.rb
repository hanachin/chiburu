# frozen_string_literal: true
module ChiburuPrototype
  module RubyIR
    # Move an owned copy of the canonical core past the application records.
    # Record zero is the synthetic bootstrap and never enters the application.
    module CoreRelocation
      def self.relocate!(data, delta)
        core = data.fetch('ireps').drop(1)
        core.each do |record|
          record['id'] += delta
          record['children'].map! { |id| id + delta }
        end
        data['core_records_roots'].map! { |id| id + delta }
        data['core_methods'].transform_values! { |id| id + delta }
        data['core_fixed_definitions'].each_value { |row| row['id'] += delta }
        core.each do |record|
          record.fetch('instructions').each do |ins|
            hint = ins['core_fixed']
            ins['core_fixed'] = data['core_fixed_definitions'].fetch(hint.fetch('name')) if hint
          end
        end
        data['core_intrinsic_linkage']['sites'].each { |row| row['irep'] += delta }
        %w[irep_owners irep_nesting].each do |key|
          data[key].transform_keys! { |id| (id.to_i + delta).to_s }
        end
        core
      end
    end
  end
end
