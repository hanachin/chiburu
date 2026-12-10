# frozen_string_literal: true
# Establish the reviewed emitter method chain before loading analysis helpers.
require_relative '../chiburu/lib/execution_compiler'
require_relative 'analysis_session'
require_relative '../chiburu/lib/selector_body_release'

module ChiburuPrototype
  module RubyIR
    module AnalysisAdapters
      # Explicit consumer inventory. Algorithms continue reading Program-owned
      # lossless records; these adapters do not change their proof methods.
      ENGINES = %w[
        GenericReachability DemandReceiverRetentionAdapter ReceiverFacts RootEntryReceiverFacts SelectorExecutionClosure
        ExecutionReachabilityProof ClassScopedRetentionProof PrimitiveCallFreeRetentionProof
        CallableBodyClosure HandlerFreePrefix ReceiverDispatchContext ClassRefDispatchContext
        ConstructorReceiverFlow BlockArgumentFlow RescueReceiverFlow RbsFieldReceiverFlow
        NativeCloneReceiverFlow EntryPredicateSemantics EntryPredicateScope LexicalBlockEffect
        PrivateRestArrayScope FrozenSymbolBlockRelation NativeClassEqualityGuard TypedCallRelations
        NativeInstanceTypeResult RbsBlockSelfContracts FieldBlockSelfRelation AbsentConstantPrefix
        StrictMethodArityPrefix CoreEmptyArrayQuery ArrayBlockSelfRelation RbsKeywordYieldRelation
        NativeMethodMetadataUse NativeRubyLookupSuccess RbsClassFieldFlow RbsInstanceReturnTypes
        CoreNativeForwarderSummary MethodValueFlow FiniteInterpolationFlow
        MethodImplementationRootScope::Assessment MethodImplementationClosureRoles::Inventory
        RubyReentryContracts::Authority
      ].freeze
      def self.install!
        ENGINES.each do |name|
          file = name.split('::').first.gsub(/([a-z0-9])([A-Z])/, '\\1_\\2').downcase
          file = 'classref_dispatch_context' if file == 'class_ref_dispatch_context'
          require_relative '../chiburu/lib/' + file
          klass = name.split('::').inject(ChiburuPrototype) { |scope, part| scope.const_get(part, false) }
          adapter = Module.new do
            define_method(:initialize) do |input, *args, **kwargs, &block|
              session = AnalysisSession.current
              if session
                binding = session.bind(input, name)
                @ruby_ir_analysis_binding = binding
                input = binding.view
              end
              super(input, *args, **kwargs, &block)
            end
            attr_reader :ruby_ir_analysis_binding
          end
          klass.prepend(adapter)
        end
        CallableBodyClosure.prepend(CallableCache)
        BlockArgumentFlow.prepend(BlockCatalog)
      end
      # Program has already validated every IREP ID and catalog membership.
      # Reuse that exact immutable catalog instead of rebuilding it for every
      # operand proof. The proof and prefix algorithms remain unchanged.
      module BlockCatalog
        def initialize(input)
          session = AnalysisSession.current
          return super unless session
          binding = session.bind(input, 'BlockArgumentFlow')
          @ruby_ir_analysis_binding = binding
          @snapshot = binding.view
          @records = session.records(binding.program)
          @catalog_valid = true
          @cfg = CallableBodyClosure.new(@snapshot)
          @prefix = HandlerFreePrefix.new(@snapshot)
        end
      end
      module CallableCache
        def initialize(input)
          session = AnalysisSession.current
          return super unless session
          binding = session.bind(input, 'CallableBodyClosure')
          @ruby_ir_analysis_binding = binding
          @ruby_ir_index = session.index(binding.program)
          @records = session.records(binding.program)
        end
        def analyze_record(record_or_id, additional_entry_indices: [])
          return super unless @ruby_ir_index
          record = record_or_id.is_a?(Integer) ? @records[record_or_id] : record_or_id
          return super unless record.is_a?(Hash) && @records[record['id']].equal?(record) &&
            additional_entry_indices.is_a?(Array) && additional_entry_indices.all? { |v| v.is_a?(Integer) }
          @ruby_ir_index.raw_body(record['id'], additional_entry_indices: additional_entry_indices)
        end
      end
    end
    AnalysisAdapters.install!
  end
end
