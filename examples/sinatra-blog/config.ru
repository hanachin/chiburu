# frozen_string_literal: true

if defined?(Chiburu)
  require "chiburu/rack"
  Chiburu::Rack.stub_unsupported_classes
  require "chiburu/sinatra"
end

require_relative "app"
require "chiburu/cloudflare"
require "chiburu/cloudflare/access"

use Cloudflare::Access
use Cloudflare::Rack, d1: ["DB"]
run Blog.new!
