# frozen_string_literal: true

require 'json'
require 'rack/builder'
require 'rack/mock'
require 'stringio'

app = Rack::Builder.parse_file(File.join(__dir__, 'config.ru'))
raise 'expected production' unless Sinatra::Application.production?

# Exercise query parsing, log escaping and the two directions of rounding
# at a half-way digit, including back-to-back reads of the same clock.
requests = [
  ['GET', 'localhost', '/', '', 125],
  ['GET', 'blog.example.org', '/', '', 0],
  ['GET', '[::1]:8080', '/', '', 1500],
  ['GET', 'localhost', '/', 'tag=one&tag=two', 1.25],
  ['GET', 'localhost', '/', 'q=%E6%97%A5%E6%9C%AC', 250],
  ['GET', 'localhost', '/', 'q=%', 10],
  ['GET', 'localhost', '/', 'q=%FF', 15],
  ['GET', 'localhost', '/', "x=a\tb", 80],
  ['GET', 'localhost', '/', "x=a\nb", 81],
  ['GET', 'localhost', '/', 'x=沖縄', 82],
  ['GET', 'localhost', '/', 'q=1', 31.25],
  ['GET', 'localhost', '/missing', '', 93.75],
  ['GET', 'localhost', '/missing/page', 'why=1', 125],
  ['HEAD', 'localhost', '/', '', 125],
  ['POST', 'localhost', '/', '', 125]
]

cases = requests.map do |method, host, path, query, elapsed_ms|
  errors = StringIO.new
  env = Rack::MockRequest.env_for("http://localhost#{path}", method: method, 'HTTP_HOST' => host.b,
                                  'QUERY_STRING' => query.b, 'rack.errors' => errors)
  # Use the same Rack fields the Worker supplies.
  env.delete('SERVER_PROTOCOL')
  status, headers, body = app.call(env)
  bytes = +''
  begin
    body.each { |part| bytes << part }
  ensure
    body.close if body.respond_to?(:close)
  end
  log = errors.string.lines.last
  raise "missing access log for #{host}" unless log&.match?(/ \d+\.\d{4}\n\z/)
  [method, host, path, query, elapsed_ms, status, headers.slice('content-type', 'x-frame-options', 'x-content-type-options'), bytes,
   log.sub(/\[.+?\]/, '[time]').sub(/\d+\.\d{4}\n\z/, format("%.4f\n", elapsed_ms / 1000.0))]
end
puts JSON.generate([ENV.fetch('APP_ENV'), cases])
