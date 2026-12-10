# frozen_string_literal: true
module ChiburuPrototype
  # Ordinary mapped methods with no saved closure body enter with lexical=0.
  # Only that entry can use its own nil/Proc block as block_given?'s result.
  # Closure entries and captured method environments deliberately stay TOP.
  module CurrentMethodBlockQuery
    module_function
    def supported?(snapshot:,record_id:,ordinary_method_entry:,runtime_bound:)
      return false unless ordinary_method_entry == true && runtime_bound == true && record_id.is_a?(Integer)
      methods=snapshot.fetch('methods',{});core=snapshot.fetch('core_methods',{})
      aliases=snapshot.fetch('method_native_aliases',{});closures=snapshot.fetch('method_closures',{})
      return false unless [methods,core,aliases,closures].all? { |t|t.is_a?(Hash) }
      return false unless [methods,core,aliases].all? do |table|
        table.keys.all? { |key|key.is_a?(String) && key.include?('#') && !key.end_with?('#block_given?') }
      end
      mappings=core.merge(methods).select { |_key,id|id==record_id }.keys
      return false if mappings.empty? || mappings.any? { |key|closures.key?(key) }
      classes=snapshot['classes']
      classes.is_a?(Hash) && classes.values.all? do |row|
        row.is_a?(Hash) && (!row.key?('undefined_methods') ||
          row['undefined_methods'].is_a?(Array) && row['undefined_methods'].all? { |n|n.is_a?(String) && n!='block_given?' })
      end
    rescue StandardError, SystemStackError
      false
    end
  end
end
