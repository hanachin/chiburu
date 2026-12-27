# frozen_string_literal: true

require 'rack/builder'
require 'rack/mock'
require 'json'

app = Rack::MockRequest.new(Rack::Builder.parse_file(File.join(__dir__, 'config.ru')))
# Keep Sinatra's default serializer on CRuby. Give the other runtime the
# same data in Rack's V2 JSON format and send identical CSRF tokens.
auth = Rack::Protection::AuthenticityToken
csrf = auth.random_token
data = {'count' => 17, 'csrf' => csrf, 'session_id' => SecureRandom.hex(32)}
cookie = lambda do |json|
  wire = Rack::Session::Encryptor.new(SessionExample.session_secret, serialize_json: json).encrypt(data)
  "rack.session=#{Rack::Utils.escape(wire)}"
end
header = cookie.call(false)
checks = [csrf, auth.token({csrf: csrf}), auth.token({csrf: csrf}, path: '/count'),
          auth.token({csrf: csrf}, path: '/other'), auth.token({csrf: csrf}, path: '/count', method: :put),
          auth.random_token, 'invalid!'].map do |token|
  response = app.post('https://example.org/count', 'HTTP_COOKIE' => header,
    'HTTP_SEC_FETCH_SITE' => 'cross-site', 'HTTP_X_CSRF_TOKEN' => token)
  [token, response.status, response.body]
end
raise 'unexpected CSRF outcomes' unless checks.map(&:last) == %w[17 17 17 0 0 0 0]

# Use a single cookie jar across routes and verify both persistence and reset.
flow = %w[/hello/Ada /count /hello/Ben /reset /hello/Ada].map do |path|
  env = {'HTTP_COOKIE' => header}
  response = if path == '/count'
               app.post("https://example.org#{path}", env.merge('HTTP_SEC_FETCH_SITE' => 'cross-site',
                 'HTTP_X_CSRF_TOKEN' => csrf))
             else
               app.get("https://example.org#{path}", env)
             end
  header = response['set-cookie'].split(';').first
  [path, response.status, response.body]
end
raise 'unexpected session flow' unless flow.map(&:last) == ['Hello Ada! 18', '18', 'Hello Ben! 19', 'reset', 'Hello Ada! 1']

# The path builder conditionally appends a trailing slash before dispatch.
paths = %w[/hello%2FAda /hello/Ada/ /hello//Ben].map do |path|
  response = app.get("https://example.org#{path}")
  [path, response.status, response.body]
end
puts JSON.generate([cookie.call(true), checks, flow, paths])
