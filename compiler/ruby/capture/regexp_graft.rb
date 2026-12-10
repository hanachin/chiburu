# frozen_string_literal: true
require_relative 'function_append'
require_relative 'initialization_vm'
require_relative '../chiburu/lib/regexp_core_graft'
module ChiburuPrototype
  module RubyIR
    module RegexpGraft
      METHOD_KEY = RegexpCoreGraft::METHOD_KEY
      def self.apply(program, app_rite, mrbc: ENV['MRBC'])
        raise ArgumentError, 'RubyIR::Program required' unless program.instance_of?(Program)
        snapshot = program.snapshot
        return program if snapshot.fetch('methods', {}).key?(METHOD_KEY) || snapshot.fetch('core_methods', {}).key?(METHOD_KEY)
        raise ArgumentError, 'MRBC environment variable is required (mruby 4.0)' unless mrbc && File.executable?(mrbc)
        append = FunctionAppend.new(program)
        count = append.next_id
        refreshed = nil
        Dir.mktmpdir('chiburu-ir-regexp-graft') do |directory|
          source = File.join(directory, 'core.rb'); binary = File.join(directory, 'core.mrb')
          File.write(source, CoreLibrarySource.source)
          output, status = Open3.capture2e(mrbc, '-o', binary, source)
          raise Unsupported, "current core RITE compile failed: #{output}" unless status.success?
          # restore owns its mutable copy and validates RITE/heap identity.
          # Do not copy the entire immutable Program before this boundary.
          vm = InitializationVM.restore_program(app_rite, program)
          root_id = vm.root_app_id
          vm.install_core(File.binread(binary))
          raise Unsupported, 'core graft changed captured application root' unless vm.root_app_id == root_id
          # Retain snapshot validation/export behavior for now, but serialize
          # only appended IREPs, not the old IREPs/classes/heap a second time.
          refreshed = vm.initialization_image
          vm = nil
        end
        raw = refreshed.fetch('ireps')
        raise Unsupported, 'core graft did not append current core records' if raw.length < count
        raise Unsupported, 'core graft changed the captured application root' unless refreshed.fetch('root_app_id') == snapshot.fetch('root_app_id')
        id = refreshed.fetch('core_methods', {})[METHOD_KEY]
        raise Unsupported, 'current core RITE does not define Regexp#named_captures' unless id.is_a?(Integer) && id >= count
        additions = RuntimeImport.copy(raw.drop(count))
        raw_root = raw.fetch(0)
        children = raw_root.key?(:children) ? raw_root.fetch(:children) : raw_root.fetch('children')
        roots = children.select { |child| child >= count }
        raise Unsupported, 'current core root is missing from the application IREP' if roots.empty?
        changes = {'core_methods' => snapshot.fetch('core_methods', {}).merge(METHOD_KEY => id)}
        changes['core_records_roots'] = (Array(snapshot['core_records_roots']) + roots).uniq if snapshot.key?('core_records_roots')
        # The VM export contains the whole transient heap. Drop it before
        # allocating the immutable revision and its dependency digests.
        refreshed = raw = raw_root = children = nil
        append.publish(additions: additions, roots: roots, update_rlen: false, snapshot_changes: changes)
      end
    end
  end
end
