# frozen_string_literal: true

require "chiburu/cloudflare"
require_relative "app"

use Cloudflare::Rack, d1: ["DB"]
use ArticleInput
run ArticlesAPI
