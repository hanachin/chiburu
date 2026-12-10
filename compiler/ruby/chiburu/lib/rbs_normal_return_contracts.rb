# frozen_string_literal: true
require 'json'
require 'digest'
require_relative 'rbs_type_contracts'

module ChiburuPrototype
  # Explicit, trusted application signatures. Normal-return types are a user
  # contract, not inferred heap invariants, dispatch effects, or deletion proof.
  class RbsNormalReturnContracts
    ENV_KEY = 'CHIBURU_RBS_FILES'
    attr_reader :sources, :type_contracts

    def self.configured_paths
      raw = ENV[ENV_KEY]
      return [] if raw.nil? || raw.empty?
      paths = JSON.parse(raw)
      raise ArgumentError, "#{ENV_KEY} must be a JSON array of paths" unless
        paths.is_a?(Array) && paths.all? { |p| p.is_a?(String) && !p.empty? }
      paths
    end

    def initialize(paths: self.class.configured_paths, inline_paths: RbsTypeContracts::BUILTIN_INLINE_PATHS)
      @rules = {}
      @type_contracts = RbsTypeContracts.new(paths: [RbsTypeContracts::BUILTIN_PATH] + paths,
        inline_paths: inline_paths,
        constant_paths: RbsTypeContracts.standard_constant_paths(libraries: ['socket']))
      @sources = @type_contracts.sources
      @type_contracts.methods.each do |mapping, overloads|
        next unless mapping.start_with?('SingletonClass:')
        owner, selector = mapping.delete_prefix('SingletonClass:').split('#', 2)
        rows = overloads.map { |mt| literal_singleton_return(mt) }
        # Any unsupported overload might overlap a literal overload. Never
        # narrow from only the convenient subset of a method's signatures.
        @rules[[owner, selector]] = rows.freeze if rows.all?
      end
      @rules.freeze
    end

    def manifest
      {'authority'=>'explicit_user_trusted_rbs_normal_return_contract',
       'sources'=>sources, 'overload_count'=>@rules.values.sum(&:length),
       'scope'=>'one literal Symbol positional argument; singleton class or receiver self return with optional nil',
       'effects_proven'=>false, 'retention_authorized'=>false}
    end

    # Every possible receiver and Symbol must have a matching signature.
    # Overlaps union their returns; a missing alternative stays unknown.
    def normal_return(receiver_names:, selector:, symbol_names:, classes:)
      return unless receiver_names.is_a?(Array) && !receiver_names.empty? &&
        symbol_names.is_a?(Array) && !symbol_names.empty?
      selected = receiver_names.product(symbol_names).flat_map do |owner, symbol|
        mapping = @type_contracts.inherited_method_mapping(owner, selector, singleton: true)
        declared_owner = mapping && mapping.split('#', 2).first.delete_prefix('SingletonClass:')
        return if declared_owner && declared_owner != owner &&
          !@type_contracts.hierarchy_receipt({'classes'=>classes}, owner)
        rows = @rules.fetch([declared_owner, selector], []).select { |row| row['symbol'] == symbol }
        return if rows.empty?
        # RBS `self` on a singleton method denotes the actual class-object
        # receiver, including when the method is inherited by a subclass.
        rows.map { |row| row['receiver_self'] ? row.merge('classrefs'=>[owner].freeze) : row }
      end
      names = selected.flat_map { |row| row['classrefs'] }.uniq.sort
      return unless names.all? { |name| classes.key?(name) }
      {'classrefs'=>names.freeze, 'nullable'=>selected.any? { |row| row['nullable'] },
       'authority'=>'explicit_user_trusted_rbs_normal_return_contract'}.freeze
    end

    private

    def literal_singleton_return(mt)
      fn = mt.type
      return unless mt.type_params.empty? && mt.block.nil? && fn.required_positionals.length == 1 &&
        fn.optional_positionals.empty? && fn.rest_positionals.nil? && fn.trailing_positionals.empty? &&
        fn.required_keywords.empty? && fn.optional_keywords.empty? && fn.rest_keywords.nil? &&
        fn.required_positionals.first.type.is_a?(RBS::Types::Literal) &&
        fn.required_positionals.first.type.literal.is_a?(Symbol)
      result = fn.return_type
      nullable = result.is_a?(RBS::Types::Optional)
      result = result.type if nullable
      if result.is_a?(RBS::Types::Bases::Self)
        return {'symbol'=>fn.required_positionals.first.type.literal.to_s.freeze,
          'classrefs'=>[].freeze, 'receiver_self'=>true, 'nullable'=>nullable}.freeze
      end
      return unless result.is_a?(RBS::Types::ClassSingleton)
      raise ArgumentError, 'RBS return contracts require a fully qualified return type' unless
        result.name.namespace.absolute?
      {'symbol'=>fn.required_positionals.first.type.literal.to_s.freeze,
       'classrefs'=>[result.name.to_s.delete_prefix('::').freeze].freeze, 'nullable'=>nullable}.freeze
    end
  end
end
