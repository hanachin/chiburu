# frozen_string_literal: true
require 'set'

module ChiburuPrototype
  # A bounded self fact for selector-closure work items. Entering a saved
  # mapping proves only that its mapping owner appeared somewhere on the
  # receiver's lookup ancestry. It does not prove a lookup winner or that the
  # receiver is an instance versus a Class/Module object. A separately
  # certified saved-entry context may additionally restrict lookup roots.
  class ReceiverDispatchContext
    Bound = Struct.new(:kind, :anchor, :instance_type, :lookup_roots, keyword_init: true) do
      def signature
        base=instance_type ? [kind,anchor,instance_type.to_h] : [kind,anchor]
        lookup_roots ? base+[lookup_roots] : base
      end

      def to_h
        value={'state'=>'finite_lookup_ancestor', 'kind'=>kind, 'anchor'=>anchor,
          'instance_type'=>instance_type&.to_h,
          'semantics'=>kind == 'owner_union' ? 'disjunction of owner-ancestry receiver domains' : 'the mapped owner is on self lookup ancestry; candidate owners are the union of all known lookup roots containing that owner'}
        if lookup_roots
          value['lookup_roots']=lookup_roots
          value['semantics']='lookup roots certified for this saved entry invocation; not an IREP-wide receiver restriction'
        end
        value
      end
    end

    def initialize(snapshot)
      classes = snapshot.fetch('classes', {})
      @classes = classes.is_a?(Hash) ? classes : {}
      @class_names_by_id = Hash.new { |hash, key| hash[key] = [] }
      @classes.each do |name, row|
        @class_names_by_id[row['id']] << name if row.is_a?(Hash) && row['id'].is_a?(Integer)
      end
      @metadata_complete = validate_metadata
      @owners_cache = {}
      @owner_closure_cache = {}
    end

    def metadata_complete? = @metadata_complete == true

    def for_instance_type(type)
      return unless type && !type.names.empty? && type.names.none? { |name| name.start_with?('SingletonClass:') }
      bounds = type.names.map { |name| for_mapping("#{name}#_") }
      return unless bounds.all?
      bound = bounds.reduce { |left,right| union(left,right) }
      return unless bound
      Bound.new(kind: bound.kind, anchor: bound.anchor, instance_type: type).freeze
    end

    # A mapped Ruby method is entered only after lookup reaches that mapping's
    # owner, so the owner is a sound lower bound on the executing receiver's
    # ancestry. Unknown or malformed owners stay TOP.
    def for_mapping(mapping)
      return nil unless @metadata_complete && mapping.is_a?(String)
      owner = mapping.split('#', 2).first
      return nil unless owner && @classes.key?(owner)

      if owner.start_with?('SingletonClass:')
        base = owner.delete_prefix('SingletonClass:')
        row = @classes[base]
        return nil unless row && singleton_class_name(base) == owner
      elsif owner.empty?
        return nil
      end

      Bound.new(kind: 'owner_ancestor'.freeze, anchor: owner.freeze).freeze
    rescue StandardError
      nil
    end

    # Keep every selector mapping whose owner could occur in a receiver chain
    # that already contains the known mapped owner. Enumerating all graph
    # nodes as possible starts intentionally includes object-specific singleton
    # classes, singleton-class inheritance, instance classes, Class/Module
    # receivers, prepends, and includes. Unknown mapping owners remain
    # candidates at the call site.
    def possible_lookup_owners(bound)
      if bound.is_a?(Bound) && bound.lookup_roots
        return nil unless metadata_complete? && bound.kind=='owner_ancestor' &&
          bound.lookup_roots.is_a?(Array) && !bound.lookup_roots.empty?
        domains=bound.lookup_roots.map do |root|
          owners=owner_closure(root)
          return nil unless owners && owners.include?(bound.anchor)
          owners
        end
        return domains.reduce(Set.new,:|).freeze
      end
      if bound.is_a?(Bound) && bound.kind == 'owner_union'
        domains = anchors(bound).map { |name| possible_lookup_owners(for_mapping("#{name}#_")) }
        return nil if domains.empty? || domains.any?(&:nil?)
        return domains.reduce(Set.new, :|).freeze
      end
      return nil unless bound.is_a?(Bound) && bound.kind == 'owner_ancestor' && @metadata_complete
      return @owners_cache[bound.anchor] if @owners_cache.key?(bound.anchor)
      return @owners_cache[bound.anchor] = nil unless @classes.key?(bound.anchor)

      owners = Set.new
      @classes.each_key do |start|
        closure = owner_closure(start)
        return @owners_cache[bound.anchor] = nil unless closure
        next unless closure.include?(bound.anchor)
        owners.merge(closure)
      end
      @owners_cache[bound.anchor] = owners.freeze
    rescue StandardError
      nil
    end

    # Disjunction of ancestry domains, never an intersection of owners.
    def union(left, right)
      return nil unless left.is_a?(Bound) && right.is_a?(Bound)
      if left.anchor == right.anchor && left.kind == right.kind && left.instance_type && right.instance_type
        type = left.instance_type.join(right.instance_type)
        if type
          roots=(left.lookup_roots+right.lookup_roots).uniq.sort.freeze if left.lookup_roots && right.lookup_roots
          return Bound.new(kind:left.kind,anchor:left.anchor,instance_type:type,lookup_roots:roots).freeze
        end
      end
      names = (anchors(left) + anchors(right)).uniq.sort
      return nil if names.empty? || !names.all? { |name| @classes.key?(name) }
      return nil unless possible_lookup_owners(left) && possible_lookup_owners(right)
      return for_mapping("#{names.first}#_") if names.length == 1
      Bound.new(kind: 'owner_union'.freeze, anchor: names.freeze).freeze
    end

    def anchors(bound)
      return [] unless bound.is_a?(Bound)
      return [bound.anchor] if bound.kind == 'owner_ancestor'
      return bound.anchor if bound.kind == 'owner_union' && bound.anchor.is_a?(Array)
      []
    end

    def mapping_owner_possible?(bound, mapping)
      owners = possible_lookup_owners(bound)
      return true unless owners
      owner = mapping.is_a?(String) ? mapping.split('#', 2).first : nil
      return true unless owner && @classes.key?(owner)
      owners.include?(owner)
    rescue StandardError
      true
    end

    # Nominal instance classes only. A matching singleton lookup root may
    # represent a Class object or attached instance, so decline that case.
    def nominal_receiver_classes(bound)
      return unless metadata_complete? && bound.is_a?(Bound) && bound.kind == 'owner_ancestor'
      return unless @classes.key?(bound.anchor)
      if bound.lookup_roots
        return [bound.anchor].freeze if possible_lookup_owners(bound) && bound.instance_type&.names==[bound.anchor]
        return nil
      end
      names = []
      @classes.each_key do |name|
        owners = owner_closure(name)
        return unless owners
        next unless owners.include?(bound.anchor)
        return if name.start_with?('SingletonClass:', 'SingletonObject:')
        names << name
      end
      names.empty? ? nil : names.sort.freeze
    rescue StandardError
      nil
    end

    def classref_receiver_classes(bound)
      return unless metadata_complete? && bound.is_a?(Bound) && bound.kind == 'owner_ancestor'
      return unless bound.anchor.start_with?('SingletonClass:') && @classes.key?(bound.anchor)
      names=[]
      @classes.each_key do |name|
        owners=owner_closure(name)
        return unless owners
        next unless owners.include?(bound.anchor)
        return unless name.start_with?('SingletonClass:')
        base=name.delete_prefix('SingletonClass:')
        return unless @classes.key?(base) && singleton_class_name(base)==name
        names << base
      end
      names.empty? ? nil : names.sort.freeze
    rescue StandardError
      nil
    end

    def for_method_entry(context, mapping)
      mapped=for_mapping(mapping)
      return mapped unless context.is_a?(Bound) && context.kind == 'owner_ancestor' && mapped
      roots=(context.lookup_roots || @classes.keys).filter_map do |name|
        owners=owner_closure(name)
        return mapped unless owners
        owners if owners.include?(context.anchor)
      end
      # Keep caller precision only when every represented receiver already
      # satisfies the additional ancestry proved by this target mapping.
      !roots.empty? && roots.all? { |owners| owners.include?(mapped.anchor) } ? context : mapped
    rescue StandardError
      mapped
    end

    private

    def validate_metadata
      return false unless @classes.is_a?(Hash) && @classes.all? do |name, row|
        name.is_a?(String) && row.is_a?(Hash) && row['id'].is_a?(Integer)
      end
      return false if @class_names_by_id.any? { |_id, names| names.length != 1 }

      @classes.each do |_name, row|
        parent = row['super']
        return false unless parent.nil? || parent == 0 ||
          (parent.is_a?(Integer) && @class_names_by_id[parent].length == 1)
        %w[includes prepends].each do |field|
          # The pinned normalized snapshot/runtime lookup contract interprets
          # an absent mixin array as empty; a present malformed value still
          # disables filtering.
          values = row.key?(field) ? row[field] : []
          return false unless values.is_a?(Array) && values.all? do |value|
            value.is_a?(String) && @classes.key?(value)
          end
        end
        singleton = row['singleton_class']
        return false if !singleton.nil? && (!singleton.is_a?(String) || !@classes.key?(singleton))
      end

      active = Set.new
      done = Set.new
      visit = lambda do |name|
        return false unless @classes.key?(name)
        return false if active.include?(name)
        return true if done.include?(name)
        active << name
        row = @classes.fetch(name)
        edges = Array(row['prepends']) + Array(row['includes'])
        parent = row['super']
        edges << @class_names_by_id.fetch(parent).first if parent.is_a?(Integer) && parent != 0
        edges.each { |target| return false unless visit.call(target) }
        active.delete(name)
        done << name
        true
      end
      @classes.keys.all? { |name| visit.call(name) }
    rescue StandardError
      false
    end

    def singleton_class_name(name)
      row = @classes[name]
      return nil unless row
      declared = row['singleton_class']
      candidate = declared || "SingletonClass:#{name}"
      candidate if @classes.key?(candidate)
    end

    def owner_closure(start)
      return @owner_closure_cache[start] if @owner_closure_cache.key?(start)
      return @owner_closure_cache[start] = nil unless @classes.key?(start)

      result = Set.new
      active = Set.new
      done = Set.new
      visit = lambda do |name|
        return false unless @classes.key?(name)
        return false if active.include?(name)
        return true if done.include?(name)
        active << name
        result << name
        row = @classes.fetch(name)
        targets = Array(row['prepends']) + Array(row['includes'])
        parent = row['super']
        targets << @class_names_by_id.fetch(parent).first if parent.is_a?(Integer) && parent != 0
        targets.each { |target| return false unless visit.call(target) }
        active.delete(name)
        done << name
        true
      end
      @owner_closure_cache[start] = visit.call(start) ? result.freeze : nil
    rescue StandardError
      @owner_closure_cache[start] = nil
    end
  end
end
