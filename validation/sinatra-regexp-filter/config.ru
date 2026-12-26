# frozen_string_literal: true

require "sinatra/base"

class FilterExample < Sinatra::Base
  before %r{/admin/.*} do
    halt 403, {"content-type" => "text/plain"}, ["Access required"] unless env["CHIBURU_ACCESS_EMAIL"]
  end
  get(%r{/admin/test}) { "ok" }
  not_found { [404, {"content-type" => "text/plain"}, ["missing"]] }
end
run FilterExample
