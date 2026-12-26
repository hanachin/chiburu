# frozen_string_literal: true

require 'json'
require 'rack/builder'
require 'rack/mock'

app = Rack::MockRequest.new(Rack::Builder.parse_file(File.join(__dir__, 'config.ru')))
requests = [
  ['/admin/test', false], ['/admin/test', true],
  ['/%61dmin/test', false], ['/admin%2ftest', false], ['/admin%2ftest', true],
  ['/admin/missing', false], ['/admin/missing', true],
  ['/other', false], ['/admin/', false], ['/admin/%2F', true],
  ['/administrator', false], ['/admin/%E6%B2%96%E7%B8%84', false], ['/admin', false]
]
headers = %w[content-type location x-frame-options x-content-type-options x-xss-protection]
puts JSON.generate(requests.map do |path, authorized|
  fields = authorized ? {'CHIBURU_ACCESS_EMAIL' => 'user@example.com'} : {}
  url = 'https://example.org' + path
  response = app.get(url, fields)
  [url, authorized, response.status, headers.to_h { |name| [name, response.headers[name]] }, response.body]
end)
