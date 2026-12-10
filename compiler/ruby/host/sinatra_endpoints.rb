# frozen_string_literal: true

require "sinatra/base"
require "rack/files"

class SinatraEndpoints < Sinatra::Base
  disable :logging, :sessions, :protection, :static
  set :mustermann_opts, {uri_decode: false}

  def self.endpoint(verb, path, handler)
    public_send(verb, path) { public_send(handler, env) }
  end

  not_found { unmatched(env) }
end
