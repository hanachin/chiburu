# frozen_string_literal: true
require 'set'
module ChiburuPrototype
  # An old catalog edge is redundant only if a source-bound obligation has
  # already retained a superset. The catalog itself is never proof of that.
  module NativeCallbackCatalog
    module_function
    def coverage_reason(selector, source_bound:, untyped_roots:, call_receivers:)
      return nil unless source_bound == true && selector.is_a?(String) &&
        untyped_roots.is_a?(Set) && untyped_roots.all? { |s|s.is_a?(String) }
      return 'source_bound_per_site_call_receivers' if selector=='call' && call_receivers == true
      return 'already_seeded_untyped_native_root' if untyped_roots.include?(selector)
      nil
    end
  end
end
