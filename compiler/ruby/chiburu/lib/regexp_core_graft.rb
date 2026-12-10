# frozen_string_literal: true
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'regexp_literal_lowering'
require_relative 'guest_vm'
require_relative 'core_library_source'

module ChiburuPrototype
  # Adds a newly shipped Regexp core method to an older captured snapshot.
  # The refresh VM runs only the core definition RITE; the captured application
  # initializer is never replayed. Only the appended RITE records, their root
  # edge, and the one method mapping are grafted back into the original snapshot.
  module RegexpCoreGraft
    METHOD_KEY = 'Regexp#named_captures'.freeze

    def self.apply(snapshot, app_rite, mrbc: ENV['MRBC'])
      normalized = JSON.parse(JSON.generate(snapshot))
      return normalized if normalized.fetch('methods', {}).key?(METHOD_KEY)
      return normalized if normalized.fetch('core_methods', {}).key?(METHOD_KEY)
      raise ArgumentError, 'MRBC environment variable is required (mruby 4.0)' unless mrbc && File.executable?(mrbc)

      before_records = normalized.fetch('ireps')
      original_count = before_records.length

      refreshed = nil
      Dir.mktmpdir('chiburu-regexp-core-graft') do |directory|
        source = File.join(directory, 'core.rb')
        binary = File.join(directory, 'core.mrb')
        File.write(source, CoreLibrarySource.source)
        output, status = Open3.capture2e(mrbc, '-o', binary, source)
        raise Unsupported, "current core RITE compile failed: #{output}" unless status.success?

        vm = GuestVM.restore(app_rite, normalized)
        root_id = vm.root_app_id
        vm.install_core(File.binread(binary))
        raise Unsupported, 'core graft changed captured application root' unless vm.root_app_id == root_id
        refreshed = JSON.parse(JSON.generate(vm.snapshot))
      end

      refreshed_records = refreshed.fetch('ireps')
      raise Unsupported, 'core graft did not append current core records' if refreshed_records.length < original_count
      raise Unsupported, 'core graft changed the captured application root' unless refreshed.fetch('root_app_id') == normalized.fetch('root_app_id')
      id = refreshed.fetch('core_methods', {})[METHOD_KEY]
      raise Unsupported, 'current core RITE does not define Regexp#named_captures' unless id.is_a?(Integer) && id >= original_count

      graft_records = refreshed_records.drop(original_count)
      graft_records.each_with_index do |record, index|
        raise Unsupported, 'core graft record IDs are not contiguous' unless record.fetch('id') == original_count + index
      end
      target = normalized
      target.fetch('ireps').concat(graft_records)
      roots = refreshed_records.fetch(0).fetch('children').select { |child| child >= original_count }
      raise Unsupported, 'current core root is missing from the application IREP' if roots.empty?
      target.fetch('ireps').fetch(0).fetch('children').concat(roots)
      target['core_records_roots'] = (Array(target['core_records_roots']) + roots).uniq if target.key?('core_records_roots')
      target['core_methods'] ||= {}
      target['core_methods'][METHOD_KEY] = id
      target
    end
  end
end
