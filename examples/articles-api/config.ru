# frozen_string_literal: true

if defined?(Chiburu)
  require "chiburu/rack"
  Chiburu::Rack.stub_unsupported_classes
  require "chiburu/sinatra"
end

require "chiburu/cloudflare"
require_relative "app"

if defined?(Chiburu)
  Chiburu::Sinatra.resolve_lazy_route_states(ArticlesAPI)
end

# The Worker verifies the POST media type before forwarding the body.
# Use that contract so Rack does not try to parse the JSON as form data.
class ArticlesJSONInput
  def initialize(app)
    @app = app
  end

  def call(env)
    env["rack.request.form_hash"] = {}
    @app.call(env)
  end
end

use ArticlesJSONInput if defined?(Chiburu)
use Cloudflare::Rack, d1: ["DB"]
# The Chiburu stack is configured here; the Worker handles HEAD response bodies.
run defined?(Chiburu) ? ArticlesAPI.new! : ArticlesAPI
