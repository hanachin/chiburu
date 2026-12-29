# frozen_string_literal: true

# Shared by the Rake task and the parallel regression runner.
module RegressionSuites
  TASKS = %i[
    rust native_rite extension_adapters file_bodies autoload incremental string_export core hash string mruby41
    json_symbol_keys polymorphic_dispatch sinatra_classic rack_sessions cloudflare host_services rack_http query_host multipart_host request_delegates erb_views optimizer
    host_strings method_reanalysis native_call_specialization regexp_affix_capture
    review_plan contracts diagnostics
  ].freeze
end
