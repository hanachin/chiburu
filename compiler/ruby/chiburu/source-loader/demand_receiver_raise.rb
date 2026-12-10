# frozen_string_literal: true
require 'set'

module ChiburuPrototype
  # Exact, RAISE-only contract for the compiled Kernel#raise arm. This helper
  # intentionally does not model constructor dispatch: vm_raise allocates the
  # exception directly and returns status 1.
  class DemandReceiverRaise
    NATIVE_OWNER = 'Kernel'
    SELECTOR = 'raise'

    def initialize(snapshot)
      @snapshot = snapshot
      @classes = snapshot.fetch('classes', {})
      object_rows = snapshot.fetch('objects', [])
      @objects = object_rows.to_h { |object| [object['id'], object] }
      @duplicate_object_ids = object_rows.group_by { |object| object['id'] }.select { |_id, rows| rows.length > 1 }.keys.to_set
      @class_names_by_id = @classes.group_by { |_name, row| row['id'] }.transform_values { |rows| rows.map(&:first) }
      @methods = snapshot.fetch('methods', {})
    end

    # Facts use the query's {values: [...], unknowns: [...]} shape. `arguments`
    # contains positional argument facts only. `implicit` means the operation
    # is an implicit SSEND-style call, where private Kernel#raise is legal.
    def prove(receiver:, selector:, implicit:, argc:, arguments:, heap:, world:, site:)
      return unless selector == SELECTOR && [1, 2].include?(argc)
      return unless site.is_a?(Hash) && site['irep'].is_a?(Integer) && site['pc'].is_a?(Integer)
      return unless arguments.is_a?(Array) && arguments.length == argc
      return unless closed_fact?(receiver) && receiver['values'].one?
      return unless closed_world?(world) && closed_heap?(heap)
      dispatch = selected_kernel_raise?(receiver['values'].first, implicit: implicit)
      return unless dispatch

      exception = if argc == 1
        one_argument_exception(arguments.first, site)
      else
        two_argument_exception(arguments[0], arguments[1], site)
      end
      return unless exception
      identity, exception_class, value = exception
      {
        'family' => 'RAISE', 'closed' => true, 'status' => 1,
        'target' => {'status' => 1}, 'exception' => value,
        'exception_class' => exception_class, 'identity' => identity,
        'dispatch' => dispatch,
        'world' => deep_copy(world), 'heap' => deep_copy(heap),
        'effects' => {'dispatch_world' => 'preserved', 'heap' => 'preserved',
          'proof' => "compiled vm_raise #{argc}-argument scalar arm; no constructor/callback dispatch", 'site' => site}
      }
    end

    # Exact `vm_is_a` ancestry membership for class-only rescue operands.
    # Returns nil when either hierarchy is incomplete or cyclic.
    def rescue_class_match(exception_class:, rescue_class:)
      return nil unless valid_class?(exception_class) && valid_class?(rescue_class)
      ancestors = class_ancestors(exception_class, [])
      return nil unless ancestors
      ancestors.include?(rescue_class)
    end

    # Exact class/module check used by the guest RESCUE opcode. The query
    # validates that the operand is a physical ClassRef before calling this;
    # this method proves only vm_obj_is_kind_of's saved ancestry result.
    def rescue_dispatch_match(exception_dispatch_class:, rescue_class:)
      return nil unless valid_class?(exception_dispatch_class) && valid_class?(rescue_class)
      ancestors = class_ancestors(exception_dispatch_class, [])
      return nil unless ancestors
      ancestors.include?(rescue_class)
    end

    private

    def closed_fact?(fact)
      fact.is_a?(Hash) && fact['unknowns'] == [] && fact['values'].is_a?(Array) && !fact['values'].empty?
    end

    def closed_world?(world)
      closed_fact?(world) && world['values'].all? { |value| value.is_a?(Hash) }
    end

    def closed_heap?(heap)
      heap.is_a?(Hash) && heap['unknown'] == false &&
        %w[fields hashes arrays fresh_nil_ivars].all? { |key| heap[key].is_a?(Hash) }
    end

    def exact_string?(fact)
      return false unless closed_fact?(fact) && fact['values'].one?
      value = fact['values'].first
      return false unless value.is_a?(Hash) && value['class'] == 'String' && value['class_upper_bound'] != true
      # MRBC STRING facts are exact UTF-8 pool literals represented as an
      # ordinary instance with a literal. This is emitted by the guest STRING
      # instruction and is distinct from an open RBS String upper bound or a
      # saved mutable String identity.
      if value['kind'] == 'instance' && value['literal'].is_a?(String) &&
          value['string_mode'] == 'utf8' && !value.key?('object_id') && value['fresh_string'] != true
        return true
      end
      return false unless value['kind'] == 'string'
      if value['object_id'].is_a?(Integer)
        return false if @duplicate_object_ids.include?(value['object_id'])
        object = @objects[value['object_id']]
        object && object['kind'] == 'String' && (object['class'].nil? || object['class'] == 'String')
      else
        value['fresh_string'] == true
      end
    end

    def one_argument_exception(argument, site)
      return unless closed_fact?(argument) && argument['values'].one?
      value = argument['values'].first
      return unless value.is_a?(Hash)
      if exact_string?(argument)
        return unless exception_class?('RuntimeError')
        allocation('RuntimeError', 'fresh', value, site)
      elsif value['kind'] == 'exception' && value['object_id'].is_a?(Integer)
        return if @duplicate_object_ids.include?(value['object_id'])
        object = @objects[value['object_id']]
        return unless object && object['kind'] == 'Exception' && object['class'] == value['class']
        # vm_is_a for rescue sees singleton-class ancestry. Until this helper
        # receives that dispatch class, a saved exception with a singleton
        # class cannot use the base-class rescue matcher safely.
        return if object['singleton_class']
        return unless exception_class?(value['class'])
        ['preserved', value['class'], value]
      end
    end

    def two_argument_exception(class_fact, message_fact, site)
      return unless exact_string?(message_fact) && closed_fact?(class_fact) && class_fact['values'].one?
      value = class_fact['values'].first
      return unless value.is_a?(Hash) && value['kind'] == 'class' && value['object_id'].is_a?(Integer)
      return if @duplicate_object_ids.include?(value['object_id'])
      object = @objects[value['object_id']]
      return unless object && object['kind'] == 'ClassRef' && object['name'] == value['class']
      return unless exception_class?(value['class'])
      allocation(value['class'], 'fresh', message_fact['values'].first, site)
    end

    def allocation(name, identity, message, site)
      context_id = site['call_context_id']
      context_id = nil unless context_id.is_a?(String) && context_id.match?(/\A[0-9a-f]{16,64}\z/)
      allocation_id = "vm_exception_new:#{site['irep']}:#{site['pc']}:#{context_id || 'site-only'}"
      [identity, name, {'class' => name, 'kind' => 'exception',
        'exception_identity' => allocation_id, 'allocation_site' => [site['irep'], site['pc']],
        'call_context_id' => context_id, 'message' => message}]
    end

    # Validate the complete superclass chain. A missing row, dangling id, or
    # cycle is unknown rather than evidence of Exception ancestry.
    def exception_class?(name)
      return false unless name.is_a?(String) && valid_class?('Exception') && valid_class?(name)
      seen = []
      current = name
      while current
        return false if seen.include?(current)
        return false unless valid_class?(current)
        return true if current == 'Exception'
        seen << current
        row = @classes[current]
        return false unless row.is_a?(Hash)
        parent_id = row['super']
        return false if parent_id.nil?
        parent = class_parent(parent_id)
        return false unless parent
        current = parent
      end
      false
    end

    def selected_kernel_raise?(receiver, implicit:)
      return false unless receiver.is_a?(Hash) && receiver['kind'] == 'instance' &&
        receiver['class_upper_bound'] != true && valid_class?(receiver['class'])
      object = receiver['object_id'].is_a?(Integer) ? @objects[receiver['object_id']] : nil
      return false if receiver['object_id'].is_a?(Integer) && @duplicate_object_ids.include?(receiver['object_id'])
      return false if receiver['object_id'] && (!object || object['kind'] != 'Instance' || object['class'] != receiver['class'])
      start = object && object['singleton_class'] || receiver['class']
      selected = lookup(start, SELECTOR, [])
      return false unless selected && selected[0, 2] == ['Kernel', :native]
      visibility_map = @snapshot.fetch('method_visibility', {})
      # Runtime probes disagree with the earlier WAT-only visibility reading
      # for inherited visibility changes. Refuse any subclass/module override
      # until that behavior is reconciled against the emitted binary.
      return false if selected[2].any? do |owner|
        owner != 'Kernel' && visibility_map.key?("#{owner}#raise")
      end
      visibility_owner = 'Kernel'
      visibility = visibility_map['Kernel#raise']
      return false if visibility == 'protected'
      return false unless visibility == 'public' || (visibility == 'private' && implicit)
      {'owner'=>'Kernel','selector'=>'raise','visibility'=>visibility,
        'visibility_owner'=>visibility_owner,'visibility_trail'=>selected[2]}
    end

    def lookup(owner, selector, seen, trail = [])
      return :unknown unless owner && valid_class?(owner) && !seen.include?(owner)
      seen = seen + [owner]
      trail = trail + [owner]
      row = @classes.fetch(owner)
      row.fetch('prepends', []).each do |ancestor|
        result = lookup(ancestor, selector, seen, trail)
        return :unknown if result == :unknown
        return result if result
      end
      key = "#{owner}##{selector}"
      return [owner, :blocked, trail] if @methods.key?(key) || @snapshot.fetch('method_closures', {}).key?(key) ||
        @snapshot.fetch('aot_lookup_methods', {}).key?(key) || @snapshot.fetch('method_native_aliases', {}).key?(key) ||
        Array(row['undefined_methods']).include?(selector) || Array(row['removed_native_methods']).include?(selector)
      if owner == NATIVE_OWNER && selector == SELECTOR
        return [owner, :native, trail]
      end
      return [owner, :blocked, trail] if Array(row['native_methods']).include?(selector)
      row.fetch('includes', []).each do |ancestor|
        result = lookup(ancestor, selector, seen, trail)
        return :unknown if result == :unknown
        return result if result
      end
      super_id = row['super']
      return nil if super_id.nil?
      parent = class_parent(super_id)
      return :unknown unless parent
      lookup(parent, selector, seen, trail)
    end

    def valid_class?(name)
      row = @classes[name]
      row.is_a?(Hash) && row['id'].is_a?(Integer) && @class_names_by_id[row['id']] == [name]
    end

    def class_parent(value)
      return value if value.is_a?(String) && valid_class?(value)
      return unless value.is_a?(Integer)
      names = @class_names_by_id[value]
      names.first if names&.length == 1 && valid_class?(names.first)
    end

    def class_ancestors(name, seen)
      return nil unless valid_class?(name) && !seen.include?(name)
      row = @classes.fetch(name)
      seen = seen + [name]
      result = []
      (Array(row['prepends']) + Array(row['includes'])).each do |mod|
        nested = class_ancestors(mod, seen)
        return nil unless nested
        result.concat(nested)
      end
      result << name
      super_id = row['super']
      if super_id
        parent = class_parent(super_id)
        nested = parent && class_ancestors(parent, seen)
        return nil unless nested
        result.concat(nested)
      end
      result.uniq
    end

    def deep_copy(value) = Marshal.load(Marshal.dump(value))
  end
end
