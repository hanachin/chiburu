# frozen_string_literal: true

require 'json'
require 'rack/builder'
require 'rack/mock'

app = Rack::MockRequest.new(Rack::Builder.parse_file(File.join(__dir__, 'config.ru')))
requests = [
  ['/admin/test', false], ['/admin/test', true],
  ['/admin/missing', false], ['/admin/missing', true],
  ['/other', false], ['/admin/', false], ['/admin/%2F', true],
  ['/administrator', false], ['/admin/%E6%B2%96%E7%B8%84', false], ['/admin', false]
]
puts JSON.generate(requests.map do |path, authorized|
  fields = authorized ? {'CHIBURU_ACCESS_EMAIL' => 'user@example.com'} : {}
  response = app.get(path, fields)
  [path, authorized, response.status, response.headers.fetch('content-type'), response.body]
end)
