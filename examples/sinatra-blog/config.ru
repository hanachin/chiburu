# frozen_string_literal: true

require_relative "app"
require "chiburu/cloudflare"
require "chiburu/cloudflare/access"

use Cloudflare::Access
use Cloudflare::Rack, d1: ["DB"]
run Blog
