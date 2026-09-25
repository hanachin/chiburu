# frozen_string_literal: true
require_relative '../rite'

module Chiburu
  # Converts captured phase-1 VM values into TypeVM entry facts for phase 2.
  # The snapshot remains the source of truth; this only exposes types already
  # proven by the captured runtime state.
  module FocusTypeContext
    CLASS_PAYLOAD_MASK = 0x3fff
    NATIVE_CLASS_FLAG = 0x4000
    SINGLETON_FLAG = 0x8000
    NO_CLASS = 0xffff
    USER_CLASS_BASE = 1000
    USER_OBJECT_BASE = 2000

    module_function

    def build(original_bytes:, projection_bytes:, state:)
      original = Rite.new(original_bytes)
      projection = Rite.new(projection_bytes)
      rows = state.map { |kind, index, field, value| [Integer(kind), Integer(index), Integer(field), Integer(value)] }
      classes = grouped(rows, 2)
      objects = grouped(rows, 3)
      methods = grouped(rows, 1)
      names_by_hash = symbol_names_by_hash(original)

      class_name = lambda do |index|
        row = classes[index]
        next unless row
        names = names_by_hash[row[3]]
        names&.one? ? names.first : nil
      end
      instance_owner = ->(index) { owner_symbol('user', class_name.call(index), index) }
      class_owner = ->(index) { owner_symbol('user_class', class_name.call(index), index) }

      scoped_constant_types = Hash.new { |hash, scope| hash[scope] = {} }
      scope_parents = {}
      classes.each do |index, row|
        name = class_name.call(index)
        namespace = row.fetch(4, 0)
        scoped_constant_types[namespace][name] = class_owner.call(index) if name
        scope_parents[index + 1] = namespace
      end
      constant_types = scoped_constant_types.fetch(0, {}).dup

      record_scopes = {}
      rows.each do |kind, index, _field, scope|
        next unless kind == 5
        record = projection.records[index]
        record_scopes[record[:position]] = scope if record
      end

      entry = {}
      root = {}
      rows.each do |kind, register, _field, raw|
        next unless kind == 6
        type = value_type(raw, classes, objects, instance_owner, class_owner)
        root[register] = type if type
      end
      entry[0] = root unless root.empty?

      # The focus snapshot captures the method table after phase 1. At this
      # specialization boundary it is a closed-world call map for known owners.
      call_targets = {}
      methods.each_value do |row|
        name_candidates = names_by_hash[row[1]]
        next unless name_candidates&.one?
        name = name_candidates.first
        irep = row[2]
        owner_key = row[3]
        next if (owner_key & NATIVE_CLASS_FLAG) != 0
        next unless irep && irep < projection.records.size
        singleton = (owner_key & SINGLETON_FLAG) != 0
        class_index = (owner_key & CLASS_PAYLOAD_MASK) - 1
        next unless class_index >= 0 && classes.key?(class_index)
        owner = singleton ? class_owner.call(class_index) : instance_owner.call(class_index)
        call_targets[[owner, name]] = irep
      end

      class_instances = classes.keys.to_h { |index| [class_owner.call(index), instance_owner.call(index)] }
      collection_subclasses = classes.values.any? { |row| [4, 5].include?(row.fetch(5, 0)) }
      builtin_method_table_stable =
        classes.values.none? { |row| row.fetch(1, 0) != 0 || row.fetch(2, 0) != 0 || row.fetch(8, 0) != 0 || row.fetch(9, 0) != 0 } &&
        methods.values.none? do |row|
          owner = row.fetch(3, 0)
          (owner & NATIVE_CLASS_FLAG) != 0 || row.fetch(1, 0) != row.fetch(5, row.fetch(1, 0)) || row.fetch(3, 0) != row.fetch(6, row.fetch(3, 0))
        end
      diagnostics = grouped(rows, 9).fetch(0, {})
      qualified_constant_types = {object_class: scoped_constant_types.fetch(0, {}).dup}
      owner_indices = classes.keys.group_by { |index| class_owner.call(index) }
      owner_indices.each do |owner, indices|
        qualified_constant_types[owner] = indices.one? ? scoped_constant_types.fetch(indices.first + 1, {}).dup : {}
      end
      # Explicit constant values shadow class-name lookup, including unknowns.
      grouped(rows, 4).each_value do |row|
        owner = row[0] == 0 ? :object_class : class_owner.call(row[0] - 1)
        next if owner_indices.fetch(owner, []).size > 1
        Array(names_by_hash[row[1]]).each do |name|
          (qualified_constant_types[owner] ||= {})[name] = value_type(row[2], classes, objects, instance_owner, class_owner)
        end
      end
      {
        closed_world: true,
        builtin_method_table_stable: builtin_method_table_stable,
        builtin_lookup_stable: classes.values.none? { |row| [1, 2, 8, 9].any? { |field| row.fetch(field, 0) != 0 } },
        changed_method_hashes: methods.values.map { |row| row.fetch(1, 0) }.uniq,
        qualified_constant_types: qualified_constant_types,
        type_owner_keys: classes.keys.each_with_object({}) do |index, map|
          (map[instance_owner.call(index)] ||= []) << index + 1
          (map[class_owner.call(index)] ||= []) << (SINGLETON_FLAG | (index + 1))
          if (name = class_name.call(index)) && classes[index].fetch(4, 0) == 0
            # RBS instance types are nominal: subclass instances also satisfy
            # the contract. Captured object and class values are exact instead.
            (map[:"rbs:#{name}"] ||= []).concat(descendant_keys(classes, index + 1))
            (map[:"rbs_singleton:#{name}"] ||= []) << (SINGLETON_FLAG | (index + 1))
          end
        end,
        hash_heap_empty: diagnostics[9] == 0,
        entry_types: entry,
        constant_types: constant_types,
        scoped_constant_types: scoped_constant_types.to_h,
        record_scopes: record_scopes,
        scope_parents: scope_parents,
        class_instances: class_instances,
        collection_subclasses: collection_subclasses,
        call_targets: call_targets
      }
    end

    def descendant_keys(classes, base)
      classes.keys.filter_map do |index|
        cursor = index + 1
        seen = []
        until cursor.zero? || seen.include?(cursor) || cursor == base
          seen << cursor
          cursor = classes.fetch(cursor - 1, {}).fetch(6, 0)
        end
        index + 1 if cursor == base
      end
    end

    def grouped(rows, kind)
      rows.select { |row| row[0] == kind }.group_by { |row| row[1] }.to_h do |index, entries|
        [index, entries.to_h { |_kind, _index, field, value| [field, value] }]
      end
    end

    def symbol_names_by_hash(rite)
      names = rite.records.flat_map { |record| rite.send(:tables, record)[:symbols] }.compact.uniq
      names.group_by { |name| hash_name(name) }
    end

    def captured_symbol_names(original_bytes:, state:)
      rite = Rite.new(original_bytes)
      names = rite.records.flat_map { |record| rite.send(:tables, record)[:symbols] }.compact.uniq
      hashes = state.filter_map do |kind, _index, field, value|
        value = Integer(value)
        next unless (Integer(kind) == 6 || Integer(kind) == 11 || (Integer(kind) == 4 && Integer(field) == 2)) && (value & 7) == 6 && value != 6
        ((value >> 3) - 1) & 0xffffffff
      end
      names.select { |name| hashes.include?(hash_name(name)) }
    end

    def hash_name(text)
      text.bytes.reduce(2166136261) { |hash, byte| ((hash ^ byte) * 16777619) & 0xffffffff }
    end

    def owner_symbol(kind, name, index)
      "#{kind}:#{name || "##{index}"}".to_sym
    end

    def value_type(value, classes, objects, instance_owner, class_owner)
      return :nil if value.zero?
      return :bool if value == 2 || value == 6
      case value & 7
      when 1 then :integer
      when 2 then :hash
      when 3 then :proc
      when 4
        native = (value >> 3) - 2
        if native >= USER_CLASS_BASE && classes.key?(native - USER_CLASS_BASE)
          class_owner.call(native - USER_CLASS_BASE)
        elsif native >= USER_OBJECT_BASE && objects.key?(native - USER_OBJECT_BASE)
          class_index = objects.fetch(native - USER_OBJECT_BASE).fetch(0, NO_CLASS)
          class_index == NO_CLASS ? nil : instance_owner.call(class_index)
        end
      when 5 then :string
      when 6 then :symbol
      when 7 then :array
      end
    end
  end
end
