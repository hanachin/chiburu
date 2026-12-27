# frozen_string_literal: true

require 'rack/builder'
require 'rack/mock'
require 'json'

app = Rack::MockRequest.new(Rack::Builder.parse_file(File.join(__dir__, 'config.ru')))
cookies = {}
rows = %w[Ada Ben Ada Ben reset Ada Ben].map do |name|
  who = name == 'reset' ? 'Ada' : name
  path = name == 'reset' ? '/reset' : "/hello/#{name}"
  header = cookies[who]
  res = app.get("https://example.org#{path}", header ? {'HTTP_COOKIE' => header} : {})
  cookie, *attributes = res['set-cookie'].split(';')
  cookies[who] = cookie
  [who, path, res.status, res.body, attributes]
end

puts JSON.generate([rows, cookies.fetch('Ada')])
