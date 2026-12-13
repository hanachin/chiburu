# frozen_string_literal: true
require_relative 'function_append'
require_relative 'core_capture'
require_relative 'core_relocation'
require_relative 'snapshot_identity'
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
        SnapshotIdentity.validate!(app_rite, snapshot)
        core = Marshal.load(Marshal.dump(CoreCapture.current_program(mrbc).snapshot))
        additions = CoreRelocation.relocate!(core, count - 1)
        roots = core.fetch('core_records_roots')
        id = core.fetch('core_methods').fetch(METHOD_KEY)
        raise Unsupported, 'invalid Regexp graft target' unless (count...count + additions.length).cover?(id)
        changes = {'core_methods' => snapshot.fetch('core_methods', {}).merge(METHOD_KEY => id)}
        changes['core_records_roots'] = (Array(snapshot['core_records_roots']) + roots).uniq if snapshot.key?('core_records_roots')
        append.publish(additions: additions, roots: roots, update_rlen: false, snapshot_changes: changes)
      end
    end
  end
end
