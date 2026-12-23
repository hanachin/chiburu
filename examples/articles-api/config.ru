# frozen_string_literal: true

if defined?(Chiburu)
  require "chiburu/rack"
  Chiburu::Rack.stub_unsupported_classes
  require "chiburu/sinatra"
end

require "chiburu/cloudflare"
require_relative "app"

use Cloudflare::Rack, d1: ["DB"]
use ArticleInput
run defined?(Chiburu) ? ArticlesAPI.new! : ArticlesAPI
