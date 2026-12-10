# frozen_string_literal: true
require 'rbs'
require 'json'
require 'digest'
require_relative 'inline_rbs_contracts'
require_relative 'rbs_call_contract'

module ChiburuPrototype
  # Shared RBS AST catalog. Types do not assert field assignment identity,
  # purity, absence of calls, escape, or body-deletion authority.
  class RbsTypeContracts
    BUILTIN_PATH = File.expand_path('../sig/reachability/analysis_types.rbs', __dir__)
    BUILTIN_INLINE_PATHS = [File.expand_path('core/parity/enumerable.rb', __dir__)].freeze
    attr_reader :sources, :methods
    def self.builtin = new(paths: [BUILTIN_PATH])

    def initialize(paths:, constant_paths: [], inline_paths: [])
      @sources = []; @methods = {}; @classes = {}; @interfaces = {}; @aliases = []; @alias_keys = {}; @resolved_aliases = {}; @type_aliases = {}; @constant_types = {}
      paths.map { |p| File.expand_path(p) }.uniq.each do |path|
        text = File.binread(path)
        @sources << {'path'=>path, 'sha256'=>Digest::SHA256.hexdigest(text)}.freeze
        RBS::Parser.parse_signature(text).last.each { |decl| read_declaration(decl, []) }
      end
      inline_paths.map { |p| File.expand_path(p) }.uniq.each do |path|
        text = File.binread(path)
        @sources << {'path'=>path, 'sha256'=>Digest::SHA256.hexdigest(text), 'scope'=>'inline_method_types'}.freeze
        InlineRbsContracts.read(text).each do |mapping, types|
          if @methods.key?(mapping) && @methods[mapping].map(&:to_s) != types.map(&:to_s)
            raise ArgumentError, "conflicting inline/RBS method #{mapping}"
          end
          @methods[mapping] ||= types
        end
      end
      # Import only constant declarations from standard signatures. Their method
      # and effect contracts remain outside this catalog's supported subset.
      constant_paths.map { |p| File.expand_path(p) }.uniq.each do |path|
        text = File.binread(path)
        @sources << {'path'=>path, 'sha256'=>Digest::SHA256.hexdigest(text), 'scope'=>'constant_types_only'}.freeze
        RBS::Parser.parse_signature(text).last.each { |decl| read_constant_declaration(decl, []) }
      end
      @classes.each_key { |owner| declared_ancestor_chain(owner) }
      @aliases.each { |owner, name, original| resolve_alias(owner, name, original, []) }
      @callback_cache = {}
      # Validate all referenced interfaces now, so missing protocols never
      # silently become an empty possible-call list.
      @methods.each_key { |mapping| interface_callbacks(mapping) }
      @sources.freeze
    end

    # RBS describes nominal ancestry. Runtime mixins and singleton lookup
    # remain independent; a signature does not prove an override absent.
    def declared_ancestor_chain(owner, seen = [])
      raise ArgumentError, 'cyclic RBS superclass' if seen.include?(owner)
      info = @classes[owner]
      return [] unless info
      parent = resolve_parent(owner, @classes.keys)
      [owner] + (parent ? declared_ancestor_chain(parent, seen + [owner]) : [])
    end

    def inherited_method_mapping(owner, selector, singleton: false)
      declared_ancestor_chain(owner).each do |name|
        mapping = "#{singleton ? 'SingletonClass:' : ''}#{name}##{selector}"
        return mapping if @methods.key?(mapping)
      end
      nil
    end

    def hierarchy_declared?(owner) = @classes.key?(owner)

    def call_contract(mapping, positional_count:, block_presence:, keywords:)
      RbsCallContract.new(@methods[mapping] || interface_method_types(mapping), positional_count: positional_count,
        block_presence: block_presence, keywords: keywords)
    end

    # Shared API contracts, with no inferred implementation/effect authority.
    # Includes and aliases need explicit expansion before they can be used here.
    def block_interface_mappings(selector, positional_count:)
      @interfaces.keys.filter_map do |owner|
        mapping="#{owner}##{selector}"
        contract=call_contract(mapping,positional_count:positional_count,block_presence:'known_non_nil',keywords:'none')
        mapping if contract.block_types && contract.block_self_types
      end
    end

    def interface_method_types(mapping)
      owner,selector=mapping.to_s.split('#',2);members=@interfaces[owner]
      return unless members && members.all? { |m|m.is_a?(RBS::AST::Members::MethodDefinition) && m.kind==:instance && !m.overloading? }
      methods=members.select { |m|m.name.to_s==selector }
      methods.flat_map { |m|m.overloads.map(&:method_type) } unless methods.empty?
    end

    # A finite value domain, not an effect or dispatch contract. Reject any
    # unsupported alternative, including unconstrained Symbol and generic aliases.
    def finite_symbols(type, scope:, seen: [])
      case type
      when RBS::Types::Literal
        type.literal.is_a?(Symbol) ? {names: [type.literal.to_s], nullable: false} : nil
      when RBS::Types::Bases::Nil
        {names: [], nullable: true}
      when RBS::Types::Optional
        row = finite_symbols(type.type, scope: scope, seen: seen)
        row && row.merge(nullable: true)
      when RBS::Types::Union
        rows = type.types.map { |t| finite_symbols(t, scope: scope, seen: seen) }
        return unless rows.all?
        {names: rows.flat_map { |r| r[:names] }.uniq.sort, nullable: rows.any? { |r| r[:nullable] }}
      when RBS::Types::Alias
        return unless type.args.empty?
        text = type.name.to_s.delete_prefix('::')
        candidates = type.name.namespace.absolute? ? [text] : scope.length.downto(0).map { |i| (scope.take(i) + [text]).join('::') }
        name = candidates.find { |n| @type_aliases.key?(n) }
        return unless name && !seen.include?(name)
        row = @type_aliases.fetch(name)
        finite_symbols(row[:type], scope: row[:scope], seen: seen + [name])
      end
    end

    # Union every overload, rather than choosing a convenient signature.
    # A normal-return value is finite only if every declaration supports it.
    def finite_return_symbols(mapping, zero_arguments: false)
      overloads = @methods[mapping]
      return unless overloads && !overloads.empty?
      if zero_arguments
        return unless overloads.all? do |mt|
          fn = mt.type
          fn.required_positionals.empty? && fn.trailing_positionals.empty? &&
            fn.required_keywords.empty? && (mt.block.nil? || mt.block.required == false)
        end
      end
      scope = mapping.split('#', 2).first.delete_prefix('SingletonClass:').split('::')
      rows = overloads.map { |mt| finite_symbols(mt.type.return_type, scope: scope) }
      return unless rows.all? && rows.none? { |row| row[:nullable] }
      names = rows.flat_map { |row| row[:names] }.uniq.sort
      return unless names.length.between?(1, 16) && names.all? { |name| !name.empty? && name.valid_encoding? }
      names.map { |name| name.dup.freeze }.freeze
    end

    # A closed keyword declaration bounds names, not values or effects.
    # Every overload must exclude arbitrary additional keyword names.
    def finite_keyword_names(mapping)
      overloads = @methods[mapping]
      return unless overloads && !overloads.empty?
      return unless overloads.all? { |mt| mt.type_params.empty? && mt.type.rest_keywords.nil? }
      names = overloads.flat_map do |mt|
        mt.type.required_keywords.keys + mt.type.optional_keywords.keys
      end.map(&:to_s).uniq.sort
      return unless names.length.between?(1, 16) && names.all? { |name| !name.empty? && name.valid_encoding? }
      names.freeze
    end

    def finite_keyword_symbols(mapping, keyword)
      overloads = @methods[mapping]
      return unless overloads && !overloads.empty?
      scope = mapping.split('#', 2).first.delete_prefix('SingletonClass:').split('::')
      rows = overloads.map do |mt|
        arg = mt.type.required_keywords[keyword.to_sym] || mt.type.optional_keywords[keyword.to_sym]
        arg && finite_symbols(arg.type, scope: scope)
      end
      return unless rows.all?
      names = rows.flat_map { |r| r[:names] }.uniq.sort
      return if names.length > 64
      {names: names, nullable: rows.any? { |r| r[:nullable] }}
    end

    # Trusted input types for a fixed required-positional layout. Every
    # overload must cover the same frame shape; alternatives form a union.
    # An unconstrained/nullable slot contributes no finite Symbol fact.
    def finite_required_symbols(mapping, required_count:)
      overloads = @methods[mapping]
      return {} unless overloads && !overloads.empty? && required_count.is_a?(Integer) && required_count.positive?
      return {} unless overloads.all? do |mt|
        fn = mt.type
        fn.required_positionals.length == required_count && fn.optional_positionals.empty? &&
          fn.rest_positionals.nil? && fn.trailing_positionals.empty? &&
          fn.required_keywords.empty? && fn.optional_keywords.empty? && fn.rest_keywords.nil?
      end
      scope = mapping.split('#', 2).first.delete_prefix('SingletonClass:').split('::')
      (0...required_count).each_with_object({}) do |index, result|
        rows = overloads.map { |mt| finite_symbols(mt.type.required_positionals[index].type, scope: scope) }
        next unless rows.all? && rows.none? { |r| r[:nullable] }
        names = rows.flat_map { |r| r[:names] }.uniq.sort
        if names.length.between?(1, 16) && names.all? { |name| !name.empty? && name.valid_encoding? }
          result[index] = names.map { |name| name.dup.freeze }.freeze
        end
      end.freeze
    end

    def hierarchy_receipt(snapshot, owner)
      classes = snapshot['classes']
      return unless classes.is_a?(Hash) && @classes.key?(owner)
      checked = []
      declared_ancestor_chain(owner).each do |name|
        info = @classes.fetch(name); row = classes[name]
        return unless row.is_a?(Hash) && (row['module'] == true) == (info[:kind] == 'module')
        if info[:parent]
          parent = resolve_parent(name, classes.keys)
          declared_parent = resolve_parent(name, @classes.keys)
          return if declared_parent && declared_parent != parent
          return unless parent && classes[parent].is_a?(Hash) && classes[parent]['module'] != true &&
            row['super'] == classes[parent]['id']
          checked << [name, parent]
        end
      end
      {'owner'=>owner, 'kind'=>@classes.fetch(owner)[:kind],
       'declared_parents'=>checked, 'sources'=>sources,
       'scope'=>'declared nominal ancestry matches captured graph; runtime mixins retained',
       'effects_proven'=>false}.freeze
    rescue StandardError
      nil
    end

    def field_type(owner, field)
      @classes.dig(owner, :fields, field)
    end

    def type_parameters(owner)
      @classes.dig(owner, :parameters)&.dup&.freeze
    end

    def type_parameter_bounds(owner)
      @classes.dig(owner, :bounds)&.dup&.freeze
    end

    # RBS self.@x belongs to the class object, not to its instances. Keep
    # these declarations separate; they do not establish heap invariants.
    def class_field_type(owner, field)
      @classes.dig(owner, :class_fields, field)
    end

    def shared_field_type(owner, field)
      @classes.dig(owner, :shared_fields, field)
    end

    def self.standard_constant_paths(libraries:)
      repository = RBS::Repository.new
      libraries.flat_map do |library|
        directory = repository.lookup(library, nil)
        directory ? directory.glob('**/*.rbs').map(&:to_s).sort : []
      end
    end

    # Resolve a nominal constant type without treating it as a lookup/effect
    # guarantee. The caller must independently validate the saved binding.
    def constant_integer_type?(owner, name, classes:)
      type = constant_type(owner, name)
      return false unless type.is_a?(RBS::Types::ClassInstance) && type.args.empty?
      text = type.name.to_s.delete_prefix('::')
      scope = (owner || '').split('::')
      candidates = type.name.namespace.absolute? ? [text] :
        scope.length.downto(0).map { |i| (scope.take(i) + [text]).join('::') }
      candidates.find { |candidate| classes.key?(candidate) } == 'Integer'
    end

    def constant_type(owner, name)
      @constant_types[[owner, name].reject(&:empty?).join('::')]
    end

    def field_parameter(owner, field, method, index)
      type = field_type(owner, field)
      return unless type.is_a?(RBS::Types::Variable)
      info = @classes[owner]
      return unless info && info[:parameters].include?(type.name.to_s)
      overloads = @methods["#{owner}##{method}"]
      return unless overloads && !overloads.empty? && overloads.all? do |mt|
        arg = mt.type.required_positionals[index]&.type
        arg.is_a?(RBS::Types::Variable) && arg.name == type.name
      end
      {'type_parameters'=>info[:parameters].dup, 'type'=>type.name.to_s}
    end

    def array_map_relation?(selector)
      rows = @methods["Array##{selector}"]
      return false unless rows && !rows.empty?
      rows.all? do |mt|
        fn = mt.type; block = mt.block
        return false unless @classes.dig('Array', :parameters) == ['Elem'] &&
          mt.type_params.map { |p| p.name.to_s } == ['U'] &&
          fn.required_positionals.empty? && fn.optional_positionals.empty? &&
          fn.rest_positionals.nil? && fn.trailing_positionals.empty? &&
          fn.required_keywords.empty? && fn.optional_keywords.empty? && fn.rest_keywords.nil? &&
          block && block.required && block.type.required_positionals.one?
        argument = block.type.required_positionals.first.type
        result = block.type.return_type; out = fn.return_type
        argument.is_a?(RBS::Types::Variable) && argument.name.to_s == 'Elem' &&
          result.is_a?(RBS::Types::Variable) && result.name.to_s == 'U' &&
          out.is_a?(RBS::Types::ClassInstance) && out.name.to_s == '::Array' &&
          out.args.one? && out.args.first.is_a?(RBS::Types::Variable) && out.args.first.name.to_s == 'U'
      end
    end

    def interface_callbacks(mapping)
      return @callback_cache[mapping] if @callback_cache.key?(mapping)
      owner = mapping.split('#', 2).first.delete_prefix('SingletonClass:')
      scope = owner.split('::')
      names = @methods.fetch(mapping, []).flat_map do |mt|
        fn = mt.type
        params = fn.required_positionals + fn.optional_positionals + fn.trailing_positionals +
          fn.required_keywords.values + fn.optional_keywords.values
        params += [fn.rest_positionals, fn.rest_keywords].compact
        bounds = mt.type_params.filter_map(&:upper_bound_type) + Array(@classes.dig(owner, :bounds))
        params.flat_map { |param| interface_names(param.type, scope) } + bounds.flat_map { |t| interface_names(t, scope) }
      end
      @callback_cache[mapping] = names.flat_map { |n| interface_members(n, []) }.uniq.sort.freeze
    end

    def callbacks_for_selector(selector)
      @methods.keys.select { |m| m.split('#', 2).last == selector }.flat_map do |mapping|
        interface_callbacks(mapping)
      end.uniq.sort.freeze
    end

    def manifest
      {'schema'=>'rbs-type-contracts-v1', 'sources'=>sources,
       'hierarchy_count'=>@classes.length, 'method_count'=>@methods.length, 'interface_count'=>@interfaces.length, 'type_alias_count'=>@type_aliases.length,
       'interface_policy'=>'members are possible calls; receiver candidates remain conservative',
       'effects_proven'=>false, 'retention_authorized'=>false}
    end

    private

    def read_constant_declaration(decl, scope)
      case decl
      when RBS::AST::Declarations::Constant
        name = qualified(decl.name, scope)
        # Explicit application declarations take precedence over stdlib types.
        @constant_types[name] ||= decl.type
      when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module
        owner = qualified(decl.name, scope)
        decl.members.each { |member| read_constant_declaration(member, owner.split('::')) }
      end
    end

    def resolve_parent(owner, names)
      info = @classes[owner]; type = info && info[:parent]
      return unless type
      text = type.to_s.delete_prefix('::')
      candidates = if type.namespace.absolute?
        [text]
      else
        scope = owner.split('::')[0...-1]
        scope.length.downto(0).map { |i| (scope.take(i) + [text]).join('::') }
      end
      candidates.find { |name| names.include?(name) }
    end

    def qualified(name, scope)
      text = name.to_s.delete_prefix('::')
      name.namespace.absolute? || scope.empty? ? text : (scope + [text]).join('::')
    end

    def read_declaration(decl, scope)
      case decl
      when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module, RBS::AST::Declarations::Interface
        owner = qualified(decl.name, scope)
        if decl.is_a?(RBS::AST::Declarations::Interface)
          raise ArgumentError, "duplicate RBS interface #{owner}" if @interfaces.key?(owner)
          @interfaces[owner] = decl.members
        else
          info = (@classes[owner] ||= {parameters: decl.type_params.map { |p| p.name.to_s }, fields: {}, bounds: []})
          raise ArgumentError, "inconsistent RBS parameters for #{owner}" unless
            info[:parameters] == decl.type_params.map { |p| p.name.to_s }
          kind = decl.is_a?(RBS::AST::Declarations::Module) ? 'module' : 'class'
          raise ArgumentError, "inconsistent RBS declaration kind for #{owner}" if info[:kind] && info[:kind] != kind
          info[:kind] = kind
          parent = decl.is_a?(RBS::AST::Declarations::Class) && decl.super_class&.name
          if parent
            raise ArgumentError, "conflicting RBS superclass for #{owner}" if info[:parent] && info[:parent].to_s != parent.to_s
            info[:parent] = parent
          end
          info[:bounds].concat(decl.type_params.filter_map(&:upper_bound_type))
          decl.members.each do |member|
            case member
            when RBS::AST::Members::MethodDefinition
              raise ArgumentError, 'unsupported RBS method kind' unless [:instance, :singleton].include?(member.kind)
              prefix = member.kind == :singleton ? "SingletonClass:#{owner}" : owner
              raise ArgumentError, 'RBS overload continuation is not supported' if member.overloading?
              (@methods["#{prefix}##{member.name}"] ||= []).concat(member.overloads.map(&:method_type))
            when RBS::AST::Members::InstanceVariable
              raise ArgumentError, "duplicate RBS field #{owner} #{member.name}" if info[:fields].key?(member.name.to_s)
              info[:fields][member.name.to_s] = member.type
            when RBS::AST::Members::ClassInstanceVariable
              fields = (info[:class_fields] ||= {})
              raise ArgumentError, "duplicate RBS class field #{owner} #{member.name}" if fields.key?(member.name.to_s)
              fields[member.name.to_s] = member.type
            when RBS::AST::Members::ClassVariable
              fields = (info[:shared_fields] ||= {})
              raise ArgumentError, "duplicate RBS shared field #{owner} #{member.name}" if fields.key?(member.name.to_s)
              fields[member.name.to_s] = member.type
            when RBS::AST::Members::Alias
              prefix = member.kind == :singleton ? "SingletonClass:#{owner}" : owner
              key = [prefix, member.new_name.to_s]
              raise ArgumentError, 'duplicate RBS method alias' if @alias_keys[key]
              @alias_keys[key] = true
              @aliases << [prefix, member.new_name.to_s, member.old_name.to_s]
            when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module, RBS::AST::Declarations::Interface, RBS::AST::Declarations::TypeAlias, RBS::AST::Declarations::Constant
              read_declaration(member, owner.split('::'))
            else
              raise ArgumentError, "unsupported RBS member #{member.class}"
            end
          end
        end
      when RBS::AST::Declarations::TypeAlias
        name = qualified(decl.name, scope)
        raise ArgumentError, "duplicate RBS type alias #{name}" if @type_aliases.key?(name)
        @type_aliases[name] = {type: decl.type, scope: scope}
      when RBS::AST::Declarations::Constant
        name = qualified(decl.name, scope)
        raise ArgumentError, "duplicate RBS constant #{name}" if @constant_types.key?(name)
        @constant_types[name] = decl.type
      else
        raise ArgumentError, "unsupported RBS declaration #{decl.class}"
      end
    end

    def resolve_alias(owner, name, original, seen)
      key = "#{owner}##{name}"; return @methods[key] if @resolved_aliases[key]
      raise ArgumentError, 'RBS alias conflicts with a method signature' if @methods.key?(key)
      raise ArgumentError, 'cyclic RBS method alias' if seen.include?(key)
      target = "#{owner}##{original}"
      unless @methods.key?(target)
        other = @aliases.find { |o, n, _| "#{o}##{n}" == target }
        raise ArgumentError, "missing RBS alias target #{target}" unless other
        resolve_alias(*other, seen + [key])
      end
      @resolved_aliases[key] = true
      @methods[key] = @methods.fetch(target)
    end

    def interface_names(type, scope, seen = [])
      case type
      when RBS::Types::Interface
        name = type.name.to_s.delete_prefix('::')
        candidates = type.name.namespace.absolute? ? [name] : scope.length.downto(0).map { |i| (scope.take(i) + [name]).join('::') }
        resolved = candidates.find { |n| @interfaces.key?(n) }
        raise ArgumentError, "missing RBS interface #{type.name}" unless resolved
        [resolved] + type.args.flat_map { |arg| interface_names(arg, scope, seen) }
      when RBS::Types::Optional
        interface_names(type.type, scope, seen)
      when RBS::Types::Union, RBS::Types::Intersection, RBS::Types::Tuple
        type.types.flat_map { |arg| interface_names(arg, scope, seen) }
      when RBS::Types::ClassInstance
        type.args.flat_map { |arg| interface_names(arg, scope, seen) }
      when RBS::Types::Record
        (type.fields.values + type.optional_fields.values).flat_map { |arg| interface_names(arg, scope, seen) }
      when RBS::Types::Alias
        name = type.name.to_s.delete_prefix('::')
        candidates = type.name.namespace.absolute? ? [name] : scope.length.downto(0).map { |i| (scope.take(i) + [name]).join('::') }
        resolved = candidates.find { |n| @type_aliases.key?(n) }
        raise ArgumentError, "missing RBS type alias #{type.name}" unless resolved
        raise ArgumentError, 'cyclic RBS type alias' if seen.include?(resolved)
        row = @type_aliases.fetch(resolved)
        interface_names(row[:type], row[:scope], seen + [resolved]) +
          type.args.flat_map { |arg| interface_names(arg, scope, seen) }
      when RBS::Types::Proc
        raise ArgumentError, 'Proc arguments require explicit interface expansion' 
      else
        []
      end
    end

    def interface_members(name, seen)
      raise ArgumentError, 'cyclic RBS interface include' if seen.include?(name)
      @interfaces.fetch(name).flat_map do |member|
        case member
        when RBS::AST::Members::MethodDefinition
          [member.name.to_s]
        when RBS::AST::Members::Include
          interface_names(RBS::Types::Interface.new(name: member.name, args: member.args, location: nil), name.split('::')[0...-1])
            .flat_map { |n| interface_members(n, seen + [name]) }
        else
          raise ArgumentError, "unsupported RBS interface member #{member.class}"
        end
      end
    end
  end
end
