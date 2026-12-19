require 'rack'
require 'rack/body_proxy'
Rack::Request

class CustomRequest < Rack::Request
  def get_header(_name)
    @env['HTTP_X_ORIGINAL']
  end

  def hosts
    get_http_forwarded(:host)
  end
end

class << Rack::Utils
  alias parse_header forwarded_values
end

class HeaderApp
  def call(env)
    hosts = CustomRequest.new(env).hosts
    schemes = Rack::Utils.parse_header(env['HTTP_FORWARDED'])&.[](:proto)
    [200, {}, [hosts ? hosts.join('|') : '-', '/', schemes ? schemes.join('|') : '-']]
  end
end

Chiburu.run HeaderApp.new
