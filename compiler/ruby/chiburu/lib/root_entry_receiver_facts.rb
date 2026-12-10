# frozen_string_literal: true
require_relative 'receiver_facts'

module ChiburuPrototype
  # A bounded, advisory analysis for one invocation of the exported app entry.
  # Its facts must never be merged into the global IREP dispatch table: IREPs
  # may be shared by aliases or reached through other roots.
  class RootEntryReceiverFacts < ReceiverFacts
    attr_reader :lookup_metrics

    def initialize(snapshot, baseline, entry, **options)
      super
      @root_entry_class_by_id = @snapshot.fetch('classes', {}).to_h { |name, row| [row['id'], name] }
      @root_entry_lookup_cache = {}
      @root_entry_callback_class_cache = {}
      @lookup_metrics = {'calls' => 0, 'top_level_hits' => 0, 'top_level_misses' => 0,
        'recursive_steps' => 0, 'callback_class_cache_hits' => 0,
        'callback_class_cache_misses' => 0, 'callback_classes_scanned' => 0}
    end

    # ReceiverFacts repeatedly resolves the same selector against the same
    # immutable normalized snapshot. Cache only public/top-level lookups;
    # recursive lookup remains path-sensitive so prepend/include/super cycle
    # suppression has exactly the original `seen` semantics.
    def lookup(name, method, seen = [])
      @lookup_metrics['calls'] += 1 if @lookup_metrics
      return super unless seen.empty? && @root_entry_lookup_cache
      key = [name, method]
      if @root_entry_lookup_cache.key?(key)
        @lookup_metrics['top_level_hits'] += 1
        return @root_entry_lookup_cache[key]
      end
      @lookup_metrics['top_level_misses'] += 1
      @root_entry_lookup_cache[key] = root_entry_lookup_walk(name, method, [])
    end

    def initial(id, roots)
      return super unless id == @entry
      {0 => fact({'ref' => @root.fetch('id')}),
       1 => unknown('external-app-call-argument')}
    end

    # Constants can be changed through Ruby reflection and the entry ABI does
    # not establish a constant environment. The standalone probe therefore
    # keeps them unknown rather than inheriting global ClassRef assumptions.
    def constant_fact(_name)
      unknown('root-context-constant-unproven')
    end

    # A root-context experiment must not inherit the base analyzer's finite
    # callback seed: native callbacks can expose any class in the compiler
    # snapshot unless a separate contract proves otherwise.
    def native_callback_target_classes(receiver, method, callback)
      if method == 'dup' && %w[initialize_dup initialize_copy].include?(callback) && native_dup_selected?(receiver)
        candidates = types(receiver)
        return candidates.map { |value| value['class'] }.uniq if candidates && !candidates.empty?
      end
      cache = (@root_entry_callback_class_cache ||= {})
      if cache.key?(callback)
        @lookup_metrics['callback_class_cache_hits'] = @lookup_metrics.fetch('callback_class_cache_hits', 0) + 1 if @lookup_metrics
        return cache[callback]
      end
      @lookup_metrics['callback_class_cache_misses'] = @lookup_metrics.fetch('callback_class_cache_misses', 0) + 1 if @lookup_metrics
      classes = @snapshot.fetch('classes', {}).keys
      @lookup_metrics['callback_classes_scanned'] = @lookup_metrics.fetch('callback_classes_scanned', 0) + classes.length if @lookup_metrics
      cache[callback] = classes.select { |name| lookup(name, callback) }
    end

    def native_result(receiver, method, instruction, regs)
      return super unless method == 'dup' && native_dup_selected?(receiver)
      # Native Object#dup creates a different object with the same ordinary
      # class. This is only a class fact; singleton state and identity do not
      # cross the operation. `clone` intentionally has no such rule.
      AnalysisFact.known(types(receiver).map { |value| value.reject { |key, _| key == 'object_id' } })
    end

    def native_callback_binding(receiver, method, arguments, count:, block:, instruction:, record:, callback_role:, target:)
      if method == 'dup' && %w[initialize_dup initialize_copy].include?(callback_role) && native_dup_selected?(receiver)
        # dup's clone and source have the same class, but are distinct objects.
        # Both callback entry registers receive only this class-level fact.
        clone = AnalysisFact.known(types(receiver).map { |value| value.reject { |key, _| key == 'object_id' } })
        source = AnalysisFact.known(types(receiver).map { |value| value.reject { |key, _| key == 'object_id' } })
        return {0 => clone, 1 => source}
      end
      super
    end

    private

    def root_entry_lookup_walk(name, method, seen)
      return nil unless name && !seen.include?(name)
      @lookup_metrics['recursive_steps'] += 1
      next_seen = seen + [name]
      klass = @snapshot.fetch('classes', {})[name] || {}
      klass.fetch('prepends', []).each do |owner|
        key = root_entry_lookup_walk(owner, method, next_seen)
        return key if key
      end
      key = name + '#' + method
      return key if @methods.key?(key)
      return nil if NativeEquality::OWNERS.fetch(method, []).include?(name)
      klass.fetch('includes', []).each do |owner|
        key = root_entry_lookup_walk(owner, method, next_seen)
        return key if key
      end
      parent = @root_entry_class_by_id[klass['super']]
      root_entry_lookup_walk(parent, method, next_seen)
    end

    def native_dup_selected?(receiver)
      candidates = types(receiver)
      return false unless candidates && !candidates.empty?
      candidates.all? do |value|
        next false unless value['kind'] == 'instance' && @snapshot.fetch('classes', {}).key?(value['class'])
        object = value['object_id'] && @objects[value['object_id']]
        # Snapshot serialization omits the field when no singleton class was
        # materialized. Runtime vm_object_singleton(create=0) then returns 0,
        # so initial dispatch falls through to ordinary class lookup. This
        # remains an entry-state fact only; later mutation is still a barrier.
        next false unless object
        singleton = object['singleton_class']
        next false if singleton && lookup(singleton, 'dup')
        next false if relevant_dup_alias?(value['class'], singleton)
        !lookup(value['class'], 'dup')
      end
    end

    def relevant_dup_alias?(klass, singleton)
      ancestors = []
      seen = Set.new
      class_by_id = @root_entry_class_by_id || @snapshot.fetch('classes', {}).to_h { |name, row| [row['id'], name] }
      queue = [klass, singleton].compact
      until queue.empty?
        name = queue.shift
        next unless name && seen.add?(name)
        ancestors << name
        row = @snapshot.fetch('classes', {})[name] || {}
        queue.concat(Array(row['prepends']))
        queue.concat(Array(row['includes']))
        queue << class_by_id[row['super']]
      end
      @snapshot.fetch('method_native_aliases', {}).keys.any? do |selector|
        selector.end_with?('#dup') && ancestors.include?(selector.split('#', 2).first)
      end
    end
  end
end
