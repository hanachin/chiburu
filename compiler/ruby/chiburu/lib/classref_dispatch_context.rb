# frozen_string_literal: true
require 'set'

module ChiburuPrototype
  # Computes a conservative lookup-owner superset for an exact ClassRef
  # receiver. This is only a projection helper: it never chooses a lookup
  # winner and it cannot authorize deleting mappings or method bodies.
  class ClassRefDispatchContext
    MAX_CLASSREFS = 64

    REQUIRED_GATES = %i[
      direct_static_new_site
      strict_host_gate
      semantic_pins_current
      world_epoch_current
      owner_refinement_enabled
    ].freeze

    attr_reader :metadata_complete

    def initialize(snapshot)
      @snapshot = snapshot
      classes = snapshot.is_a?(Hash) ? snapshot['classes'] : nil
      @classes = classes.is_a?(Hash) ? classes : {}
      @names_by_id = {}
      @saved_classref_singletons = Hash.new { |hash, name| hash[name] = [] }
      @metadata_complete = validate_graph
      @closure_cache = {}
    rescue StandardError
      @snapshot ||= nil
      @classes ||= {}
      @names_by_id ||= {}
      @saved_classref_singletons ||= Hash.new { |hash, name| hash[name] = [] }
      @metadata_complete = false
      @closure_cache ||= {}
    end

    def metadata_complete? = @metadata_complete == true

    # Return a frozen Set of all possible lookup owners, or nil when the
    # receiver fact, class graph, or any proof gate is not exact and current.
    # `fact` is the ConstructorReceiverFlow Fact protocol: state,
    # exact_classrefs?, and classrefs. Requiring explicit true gates keeps
    # callers from accidentally treating a missing proof as permission.
    def possible_lookup_owners(fact, **gates)
      return unless REQUIRED_GATES.all? { |gate| gates[gate].equal?(true) }
      return unless metadata_complete? && exact_classref_names(fact)

      lookup_owner_union(fact)
    rescue StandardError
      nil
    end

    # A fixed ordinary send performs the same ClassRef method lookup as new.
    # Reject argument expansion and block conversion before borrowing it.
    def possible_lookup_owners_for_static_send(fact, instruction:, strict_host_gate:,
        semantic_pins_current:, world_epoch_current:, owner_refinement_enabled:)
      return unless [strict_host_gate, semantic_pins_current, world_epoch_current,
        owner_refinement_enabled].all? { |gate| gate.equal?(true) }
      return unless metadata_complete? && exact_classref_names(fact)
      return unless instruction.is_a?(Hash) && !instruction.key?('core_operation') &&
        !instruction.key?('core_fixed')
      args=instruction['args']
      return unless args.is_a?(Array) &&
        ((instruction['op']=='SEND0' && args.length==2) ||
         (instruction['op']=='SEND' && args.length==3 && args[2].is_a?(Integer) && args[2].between?(0,14)))
      lookup_owner_union(fact)
    rescue StandardError
      nil
    end

    def lookup_owner_union(fact)
      names = exact_classref_names(fact)
      owner_sets = names.map { |name| lookup_owners_for_classref(name) }
      if fact.state == 'classrefs_or_scalars'
        fact.scalar_kinds.each do |kind|
          name = {'nil'=>'NilClass', 'symbol'=>'Symbol'}.fetch(kind)
          return unless @classes[name].is_a?(Hash) && classref_module_kind(name) == false
          owner_sets << ancestry(name)
        end
      end
      return if owner_sets.any?(&:nil?)

      owner_sets.reduce(Set.new) { |union, owners| union | owners }.freeze
    rescue StandardError
      nil
    end

    private :lookup_owner_union

    # Mapping filtering belongs to the caller. Keep this predicate narrowly
    # scoped: an unknown or malformed mapping owner must remain a candidate.
    def known_owner?(owner)
      metadata_complete? && owner.is_a?(String) && @classes.key?(owner)
    rescue StandardError
      false
    end

    private

    def exact_classref_names(fact)
      return unless fact.respond_to?(:state) && fact.respond_to?(:classrefs)
      scalar_union = fact.state == 'classrefs_or_scalars' &&
        fact.respond_to?(:classrefs_or_scalars?) && fact.classrefs_or_scalars? &&
        fact.respond_to?(:scalar_kinds) && fact.scalar_kinds.is_a?(Array) &&
        !fact.scalar_kinds.empty? && (fact.scalar_kinds - %w[nil symbol]).empty?
      return unless fact.state == 'exact_classrefs' || scalar_union
      return if !scalar_union && fact.respond_to?(:exact_classrefs?) && !fact.exact_classrefs?

      names = fact.classrefs
      return unless names.is_a?(Array) && (!names.empty? || scalar_union) && names.length <= MAX_CLASSREFS
      return unless names.all? { |name| name.is_a?(String) && @classes.key?(name) }
      return unless names.all? { |name| classref_module_kind(name) != :invalid }

      names.uniq
    rescue StandardError
      nil
    end

    # The source class-flags emitter uses `(c['module'] ? 1 : 0)`, so an
    # absent or nil module marker is the ordinary Class default. Preserve that
    # source-bound meaning while refusing malformed nonboolean metadata.
    def classref_module_kind(name)
      return :invalid unless @classes.key?(name)
      value = @classes.fetch(name)['module']
      return true if value.equal?(true)
      return false if value.nil? || value.equal?(false)
      :invalid
    rescue StandardError
      :invalid
    end

    def lookup_owners_for_classref(name)
      row = @classes.fetch(name)
      roots = classref_singleton_roots(name)
      return unless roots

      singleton_owners = Set.new
      roots.each do |root|
        owners = ancestry(root)
        return unless owners
        singleton_owners.merge(owners)
      end

      # With no authoritative class-row pointer, include the catalog roots for
      # every saved superclass edge as well as any same-name object roots. This
      # safely covers variants with explicit singleton pointers and variants
      # whose runtime singleton is created lazily. A class-row pointer already
      # wins in VmObjectParity, so it is the only represented-class root used
      # for that receiver.
      include_superclass_roots = superclass_roots_available?(name)
      return if include_superclass_roots.nil?
      if include_superclass_roots
        superclass_names = classref_superclass_names(name)
        return unless superclass_names
        superclass_names.each do |ancestor_name|
          ancestor_roots = classref_singleton_roots(ancestor_name)
          return unless ancestor_roots
          ancestor_roots.each do |root|
            owners = ancestry(root)
            return unless owners
            singleton_owners.merge(owners)
          end
        end
      end

      fallback_name = classref_module_kind(name) == true ? 'Module' : 'Class'
      fallback_owners = ancestry(fallback_name)
      return unless fallback_owners

      singleton_owners | fallback_owners
    rescue StandardError
      nil
    end

    # VmObjectParity checks the class catalog before a ClassRef heap object's
    # saved singleton pointer. A non-nil class-row pointer is therefore
    # authoritative for every ClassRef of that represented class. Without
    # one, all same-name saved objects are possible variants; the lazy
    # superclass/Class/Module chain is added separately above.
    def classref_singleton_roots(name)
      row = @classes.fetch(name)
      class_pointer = row['singleton_class']
      return [class_pointer] if class_pointer.is_a?(String)

      @saved_classref_singletons.fetch(name, []).uniq
    rescue StandardError
      nil
    end

    # Return all saved superclass rows, nearest first. The current runtime's
    # lazy singleton constructor follows the saved parent field for every
    # ClassRef kind; do not infer a different rule from Ruby's nominal module
    # shape.
    def classref_superclass_names(name)
      return unless @classes.key?(name)

      names = []
      seen = Set.new([name])
      current = @classes.fetch(name)
      loop do
        parent_id = current['super']
        break if parent_id.nil? || parent_id == 0

        parent_name = @names_by_id[parent_id]
        return unless parent_name && seen.add?(parent_name)
        names << parent_name
        current = @classes.fetch(parent_name)
      end
      names
    rescue StandardError
      nil
    end

    def superclass_roots_available?(name)
      row = @classes.fetch(name)
      !row['singleton_class'].is_a?(String)
    rescue StandardError
      nil
    end

    def ancestry(start)
      return unless @classes.key?(start)
      return @closure_cache[start] if @closure_cache.key?(start)

      owners = Set.new
      active = Set.new
      visit = lambda do |name|
        return false unless @classes.key?(name)
        return false if active.include?(name)
        return true if owners.include?(name)

        active << name
        owners << name
        row = @classes.fetch(name)
        (Array(row['prepends']) + [name] + Array(row['includes'])).each do |owner|
          next if owner == name
          return false unless visit.call(owner)
        end
        parent_id = row['super']
        if parent_id.is_a?(Integer) && parent_id != 0
          parent = @names_by_id[parent_id]
          return false unless parent && visit.call(parent)
        end
        active.delete(name)
        true
      end

      @closure_cache[start] = visit.call(start) ? owners.freeze : nil
    rescue StandardError
      @closure_cache[start] = nil
    end

    def validate_graph
      return false unless @classes.is_a?(Hash) && @classes.all? do |name, row|
        name.is_a?(String) && !name.empty? && row.is_a?(Hash) &&
          row['id'].is_a?(Integer) && row['id'].positive? &&
          (!row.key?('module') || row['module'].nil? || [true, false].include?(row['module']))
      end

      @classes.each do |name, row|
        id = row['id']
        return false if @names_by_id.key?(id)
        @names_by_id[id] = name
      end

      @classes.each do |_name, row|
        parent = row['super']
        return false unless parent.nil? || parent == 0 ||
          (parent.is_a?(Integer) && @names_by_id.key?(parent))
        %w[includes prepends].each do |field|
          values = row.key?(field) ? row[field] : []
          return false unless values.is_a?(Array) && values.all? do |value|
            value.is_a?(String) && @classes.key?(value)
          end
        end
        if row.key?('singleton_class')
          singleton = row['singleton_class']
          return false unless singleton.nil? ||
            (singleton.is_a?(String) && @classes.key?(singleton))
        end
      end

      return false unless validate_saved_classref_singletons

      active = Set.new
      done = Set.new
      visit = lambda do |name|
        return false unless @classes.key?(name)
        return false if active.include?(name)
        return true if done.include?(name)

        active << name
        row = @classes.fetch(name)
        edges = Array(row['prepends']) + Array(row['includes'])
        parent_id = row['super']
        edges << @names_by_id.fetch(parent_id) if parent_id.is_a?(Integer) && parent_id != 0
        return false unless edges.all? { |target| visit.call(target) }
        active.delete(name)
        done << name
        true
      end
      @classes.keys.all? { |name| visit.call(name) }
    rescue StandardError
      false
    end

    # Saved ClassRef objects can carry an explicit singleton root when the
    # represented class row does not. Validate that inventory when supplied;
    # an omitted objects table still permits the generic lazy-chain fallback.
    # Class-row pointers remain authoritative, matching object_saved_singletons
    # in VmObjectParity, so shadowed object pointers do not affect the result.
    def validate_saved_classref_singletons
      return true unless @snapshot.is_a?(Hash) && @snapshot.key?('objects')

      objects = @snapshot['objects']
      return false unless objects.is_a?(Array)
      seen_ids = Set.new
      objects.each do |object|
        return false unless object.is_a?(Hash) &&
          object['id'].is_a?(Integer) && object['id'].positive? &&
          object['kind'].is_a?(String) && seen_ids.add?(object['id'])
        next unless object['kind'] == 'ClassRef'

        name = object['name']
        return false unless name.is_a?(String) && @classes.key?(name)
        # The class-table pointer wins before object_saved_singletons is
        # consulted, so a shadowed pointer is not runtime lookup metadata.
        next if @classes.dig(name, 'singleton_class').is_a?(String)

        pointer = object['singleton_class']
        if pointer.nil?
          next
        end
        return false unless pointer.is_a?(String) && @classes.key?(pointer)
        @saved_classref_singletons[name] << pointer
      end
      true
    rescue StandardError
      false
    end
  end
end
