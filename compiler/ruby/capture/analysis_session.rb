# frozen_string_literal: true
require_relative 'analysis_index'
require_relative '../chiburu/lib/analysis_demand_sites'

module ChiburuPrototype
  module RubyIR
    # One invocation owns its input bindings. Complex proofs are NEVER cached:
    # their source, RBS, environment, compiler-context and entry gates run afresh.
    class AnalysisSession
      SLOT = :chiburu_ruby_ir_analysis_session
      Binding = Struct.new(:program, :view, :dependencies, keyword_init: true) do
        def valid_for?(candidate) = candidate.instance_of?(Program) && candidate.digest == program.digest
        def dependency_policy
          {'snapshot'=>'all fields, including additions/removals; whole Program digest',
           'external'=>%w[compiler_sources runtime_method_chains RBS_files RBS_policy environment constructor_options compiler_context runtime_edge_audit entry_contract],
           'reuse'=>'none for proof results; external gates rerun on each analysis'}
        end
      end
      attr_reader :counts
      def self.current = Thread.current[SLOT]
      def initialize(program)
        @primary = program
        @dependencies = {}.compare_by_identity
        @inputs = {}.compare_by_identity
        @catalogs = {}.compare_by_identity
        @indexes = {}.compare_by_identity
        @records = {}.compare_by_identity
        @owned_records = {}.compare_by_identity
        @demand_indexes = {}.compare_by_identity
        @demand_counts = Hash.new(0)
        @counts = Hash.new(0)
        register(program)
      end
      def within
        prior = Thread.current[SLOT]
        Thread.current[SLOT] = self
        yield
      ensure
        Thread.current[SLOT] = prior
      end
      def register(program)
        raise ArgumentError, 'Program required' unless program.instance_of?(Program)
        unless @dependencies.key?(program)
          program.functions.each_value{|function|@owned_records[function.record]=true}
        end
        @dependencies[program] ||= program.snapshot.keys.map { |key| "snapshot/#{key}" }.freeze
        @inputs[program.snapshot] = program
        @catalogs[program.snapshot.fetch('ireps')] = program
        program
      end
      # The caller transfers its private, finalized generator graph here. Freeze
      # in place so native audit identity and all record aliases remain exact.
      def adopt_generator(generator)
        value = generator.instance_variable_get(:@snapshot)
        freeze_graph(value)
        program = Program.allocate
        program.send(:initialize_owned, value)
        register(program)
      end
      def bind(input, engine)
        if input.instance_of?(Program)
          program = register(input)
          view = program.snapshot
        elsif (program = @inputs[input])
          view = input
        elsif input.is_a?(Hash) && input.keys == ['ireps'] && (program = @catalogs[input['ireps']])
          # This intentionally restricted view must not gain other fields.
          view = input.dup.freeze
        else
          # Legacy mutable inputs are owned at this boundary, never remembered
          # by object_id. A later mutation must produce a different Program.
          program = register(Program.new(input))
          view = program.snapshot
          @counts['owned_legacy_inputs'] += 1
        end
        @counts[engine] += 1
        dependencies = @dependencies.fetch(program)
        Binding.new(program: program, view: view, dependencies: dependencies).freeze
      end
      def known_program(input)
        input.instance_of?(Program) ? register(input) : @inputs[input]
      end
      def for_program(revision)
        return self if revision.equal?(@primary)
        next_session = self.class.new(revision)
        if (prior_index = @indexes[@primary])
          next_session.instance_variable_get(:@indexes)[revision] = prior_index.for_program(revision)
        end
        next_session
      end
      def index(program) = @indexes[program] ||= AnalysisIndex.new(program)
      def records(program) = @records[program] ||= program.functions.transform_values(&:record).freeze
      def record_demand_work(kind,count)
        @demand_counts[kind]+=count
      end
      def demand_sites(record,ops:,selectors: nil)
        return nil unless @owned_records.key?(record)
        @demand_counts['queries']+=1
        index=@demand_indexes[record]
        unless index
          index=AnalysisDemandSites::Index.new(record)
          @demand_indexes[record]=index
          @demand_counts['indexed_instructions']+=index.instruction_count
        end
        result=index.query(ops:ops,selectors:selectors)
        @demand_counts['empty_queries']+=1 if result.empty?
        @demand_counts['matched_sites']+=result.length
        result
      end
      def summary
        {'demand_sites'=>@demand_counts.dup,'engines'=>@counts.dup, 'programs'=>@inputs.size,
         'proof_result_cache'=>false, 'external_dependencies'=>'fresh source/RBS/environment/options/compiler/entry gates',
         'structural_cache'=>@indexes.values.map(&:cache_summary), 'deletion_authority'=>false}
      end
      private
      def freeze_graph(value)
        case value
        when Hash then value.each { |key, child| freeze_graph(key); freeze_graph(child) }
        when Array then value.each { |child| freeze_graph(child) }
        when String, Integer, Float, TrueClass, FalseClass, NilClass
        else raise Invalid, "unsupported analysis input #{value.class}"
        end
        value.freeze
      end
    end
  end
end
