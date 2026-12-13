# frozen_string_literal: true
require 'base64'
require_relative 'core_fingerprint_facts'
require_relative 'project_capture'

module ChiburuPrototype
  module RubyIR
    # Rake owns invalidation of this local build product. It contains reference
    # data, never application authorization or a persisted Authority object.
    module CoreBuildArtifact
      SLOT = :chiburu_core_build_artifact
      SCHEMA = 'chiburu-core-build-v1'

      class Store
        attr_reader :program, :generation, :source, :core_rite, :bodies, :metadata
        def initialize(payload, mrbc:, captured: nil)
          raise Invalid, 'unsupported core build artifact' unless payload.fetch('schema') == SCHEMA
          @mrbc = File.expand_path(mrbc)
          @source = payload.fetch('source').freeze
          snapshot = payload.fetch('snapshot')
          if captured && !(captured.instance_of?(Program) && captured.snapshot.equal?(snapshot))
            raise Invalid, 'core program does not own the artifact snapshot'
          end
          @program = captured || Program.new(snapshot)
          @core_rite = Base64.strict_decode64(payload.fetch('core_rite')).freeze
          @generation = RubyIR.copy(payload.fetch('generation'))
          @bodies = RubyIR.copy(payload.fetch('bodies'))
          @metadata = RubyIR.copy(payload.fetch('metadata'))
          expected = program.functions.keys.map(&:to_s).sort
          raise Invalid, 'incomplete core build fingerprints' unless bodies.keys.sort == expected && metadata.keys.sort == expected
          freeze
        end
        def matches?(mrbc)
          mrbc && File.expand_path(mrbc) == @mrbc
        end
        def snapshot = program.snapshot
      end

      def self.produce(mrbc:)
        source = CoreLibrarySource.source
        binary = nil
        program = CoreCapture.capture(source, mrbc) { |bytes| binary = bytes }
        payload = CoreFingerprintFacts.within do
          snapshot = program.snapshot
          bodies = program.functions.keys.to_h { |id| [id.to_s, CoreSemanticUpgrade.fingerprint(snapshot, id)] }
          metadata = program.functions.keys.to_h { |id| [id.to_s, CoreSemanticUpgrade.metadata_fingerprint(snapshot, id)] }
          {'schema'=>SCHEMA, 'source'=>source, 'snapshot'=>snapshot,
           'core_rite'=>Base64.strict_encode64(binary), 'bodies'=>bodies, 'metadata'=>metadata,
           # Retain the existing ABI registry's provenance field. It is not
           # used as a Rake dependency or compared to the selected executable.
           'generation'=>CoreSemanticUpgrade.generation(snapshot, source:source, mrbc:mrbc)}
        end
        yield Store.new(payload, mrbc: mrbc, captured: program) if block_given?
        payload
      end
      def self.current
        value = Thread.current[SLOT]
        value if value.instance_of?(Store)
      end
      def self.within(store)
        prior = Thread.current[SLOT]
        raise ArgumentError, 'core build Store required' unless store.instance_of?(Store)
        Thread.current[SLOT] = store
        yield
      ensure
        Thread.current[SLOT] = prior
      end
      def self.binding
        [SLOT, SCHEMA, self, Store, Reference, Capture]
      end

      module Reference
        def current_core_snapshot(mrbc)
          store = CoreBuildArtifact.current
          return store.snapshot if store&.matches?(mrbc)
          super
        end
        def fingerprint(snapshot, id, *memo)
          store = CoreBuildArtifact.current
          return store.bodies.fetch(id.to_s).dup if memo.empty? && store && snapshot.equal?(store.snapshot)
          super
        end
        def metadata_fingerprint(snapshot, id)
          store = CoreBuildArtifact.current
          return store.metadata.fetch(id.to_s).dup if store && snapshot.equal?(store.snapshot)
          super
        end
        def generation(snapshot, source:CoreLibrarySource.source, mrbc:ENV['MRBC'])
          store = CoreBuildArtifact.current
          if store&.matches?(mrbc) && snapshot.equal?(store.snapshot) && source == store.source
            # Preserve the original mutable return value without exposing the
            # artifact's immutable tables to a caller.
            return JSON.parse(JSON.generate(store.generation))
          end
          super
        end
      end
      module Capture
        def current_program(mrbc)
          store = CoreBuildArtifact.current
          return store.program if store&.matches?(mrbc)
          super
        end
      end
    end
    CoreCapture.singleton_class.prepend(CoreBuildArtifact::Capture)
  end
  CoreSemanticUpgrade.singleton_class.prepend(RubyIR::CoreBuildArtifact::Reference)
end
