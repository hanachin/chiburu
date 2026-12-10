# frozen_string_literal: true

if defined?(Chiburu)
  # Sinatra reads the session store constant while loading with sessions disabled.
  module Rack
    module Session
      class Cookie
        def initialize(*)
          raise NotImplementedError, "Cookie sessions are unavailable in Chiburu"
        end
      end
    end
  end
end

require "rubygems/version"
require "sinatra/base"
require "rack/files"
class FilterExample < Sinatra::Base
  disable :logging, :sessions, :protection, :static, :dump_errors, :show_exceptions
  set :mustermann_opts, {uri_decode: false}
  before %r{/admin/.*} do
    halt 403, {"content-type" => "text/plain"}, ["Access required"] unless env["CHIBURU_ACCESS_EMAIL"]
  end
  get("/admin/test") { "ok" }
  not_found { [404, {"content-type" => "text/plain"}, ["missing"]] }
end
if defined?(Chiburu)
  (FilterExample.routes.values + FilterExample.filters.values).each do |entries|
    entries.each do |pattern, _, _|
      pattern.instance_eval { param_converters } if pattern.is_a?(Mustermann::AST::Pattern)
    end
  end
end
run FilterExample.new!
