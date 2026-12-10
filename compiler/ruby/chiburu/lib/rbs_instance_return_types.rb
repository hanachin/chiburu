# frozen_string_literal: true

module ChiburuPrototype
  # A nominal declaration can describe an inherited implementation. Do not
  # transfer the declaration to the implementation owner's other instances.
  class RbsInstanceReturnTypes
    def initialize(snapshot, types:)
      @s=snapshot; @types=types; @receiver=ReceiverDispatchContext.new(snapshot)
      @ancestry=ConstructorReceiverFlow.new(snapshot)
    end

    def zero_argument_return(bound, selector)
      row = call_return(bound, selector, positional_count: 0)
      row && row.last
    end

    def call_return(bound, selector, positional_count:)
      return unless bound.is_a?(ReceiverDispatchContext::Bound) && bound.kind=='owner_ancestor'
      mapping="#{bound.anchor}##{selector}"
      return unless @types.methods.key?(mapping) && @receiver.metadata_complete?
      tables=%w[methods core_methods method_native_aliases aot_lookup_methods]
      return unless tables.all? do |table|
        entries=@s.fetch(table,{})
        entries.is_a?(Hash) && entries.keys.all? do |key|
          key.is_a?(String) && key.include?('#') &&
            (key.split('#',2).last!=selector || @s['classes'].key?(key.split('#',2).first))
        end
      end
      chain=@ancestry.send(:constant_ancestors,bound.anchor)
      expected=winner(chain,selector)
      return unless expected && chain.index(expected[0])>=chain.index(bound.anchor)
      # A subtype's override/prepend must not borrow its parent's return type.
      roots=@s['classes'].keys.select do |name|
        owners=@receiver.send(:owner_closure,name)
        return unless owners
        owners.include?(bound.anchor)
      end
      return if roots.empty? || roots.any? do |name|
        winner(@ancestry.send(:constant_ancestors,name),selector)!=expected
      end
      contract=@types.call_contract(mapping,positional_count:positional_count,block_presence:'known_nil',keywords:'none')
      returns=contract.overloads.map { |mt|mt.type.return_type }
      [mapping, returns.first] if !returns.empty? && returns.all? { |type|type==returns.first }
    rescue StandardError, SystemStackError
      nil
    end

    private

    def winner(chain,selector)
      return unless chain
      chain.each do |owner|
        key="#{owner}##{selector}"; row=@s['classes'][owner]
        return unless row && @s.fetch('method_visibility',{}).fetch(key,'public')=='public'
        return if %w[undefined_methods removed_native_methods native_methods].any? { |f|row.fetch(f,[]).include?(selector) }
        return if %w[method_native_aliases aot_lookup_methods].any? { |f|@s.fetch(f,{}).key?(key) }
        %w[methods core_methods].each do |table|
          next unless @s.fetch(table,{}).key?(key)
          id=@s[table][key]
          return id.is_a?(Integer) ? [owner,table,id] : nil
        end
      end
      nil
    end
  end
end
