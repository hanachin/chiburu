# frozen_string_literal: true
module ChiburuPrototype
  # A Ruby definition on the hook owner's ancestry prevents an implicit miss.
  # This proves lookup success only: the Ruby body and all its effects remain.
  # Global vetoes deliberately avoid modeling undef and native alias precedence.
  class NativeRubyLookupSuccess
    # These helpers issue ordinary vm_send callbacks in the reviewed runtime.
    # Names are used only behind the current full source/emitter audit gate.
    ORDINARY_OWNERS=%w[$vm_hash_query $vm_hash_except_array $vm_collection_equal
      $vm_send $vm_key_equal $vm_eql $vm_key_code $vm_hash_collection
      $vm_core_try_conversion].freeze
    def self.ordinary_finite_selector?(rows,selector)
      return false unless rows.is_a?(Array)
      edges=rows.select { |r|r['selector_role']=='ruby_dispatch' && Array(r['selector_superset_names']).include?(selector) }
      !edges.empty? && edges.all? { |r|r['callee']=='$vm_send' && ORDINARY_OWNERS.include?(r['owner']) }
    rescue StandardError
      false
    end

    def initialize(snapshot)
      @snapshot=snapshot
      @cache={}
    end

    def excludes_miss?(selector:, hook_mapping:, source_bound:, ordinary_lookup: false)
      return false unless source_bound == true && ordinary_lookup == true && selector.is_a?(String) &&
        hook_mapping.is_a?(String) && hook_mapping.end_with?('#method_missing')
      key=[selector,hook_mapping]
      return @cache[key] if @cache.key?(key)
      @cache[key]=prove(selector,hook_mapping.split('#',2).first)
    rescue StandardError, SystemStackError
      false
    end

    private

    def prove(selector,owner)
      classes=@snapshot['classes'];methods=@snapshot['methods'];ireps=@snapshot['ireps']
      aliases=@snapshot.fetch('method_native_aliases',{})
      return false unless classes.is_a?(Hash) && classes.key?(owner) && methods.is_a?(Hash) &&
        ireps.is_a?(Array) && aliases.is_a?(Hash)
      return false unless classes.values.all? do |row|
        row.is_a?(Hash) && (!row.key?('undefined_methods') ||
          (row['undefined_methods'].is_a?(Array) && row['undefined_methods'].all? { |n|n.is_a?(String) } &&
            !row['undefined_methods'].include?(selector)))
      end
      return false unless aliases.keys.all? { |k|k.is_a?(String) && !k.end_with?("##{selector}") }
      # An exact own definition suffices for every lookup root containing this
      # owner, regardless of which earlier Ruby definition wins the lookup.
      id=methods["#{owner}##{selector}"]
      id.is_a?(Integer) && id>=0 && ireps.count { |r|r.is_a?(Hash) && r['id']==id }==1
    end
  end
end
