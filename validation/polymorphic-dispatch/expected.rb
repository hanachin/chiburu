# frozen_string_literal: true

require 'json'
require 'rack/builder'
require 'rack/mock'

app = Rack::MockRequest.new(Rack::Builder.parse_file(File.join(__dir__, 'config.ru')))
form = 'application/x-www-form-urlencoded'
cases = [
  ['PATCH', '/notes/7', form, 'title=+Ada+'],
  ['PATCH', '/notes/7', form, 'title='],
  ['PATCH', '/notes/7', form, ''],
  ['POST', '/notes/7', form, '_method=patch&title=hello'],
  ['POST', '/notes/7', form, '_method=PATCH&title[]=a&title[]=b'],
  ['POST', '/notes/7', form, '_method=patch&title[x]=a&title[y][]=b'],
  ['POST', '/notes/7', form, '_method=patch&title[][x]=%E6%B2%96%E7%B8%84&title[][x]=%22%5C'],
  ['POST', '/notes/7', form, '_method=delete'],
  ['POST', '/notes/7', form, '_method[]=delete'],
  ['POST', '/notes/7', form, '_method[key]=patch'],
  ['POST', '/notes/7', form, 'title=header', 'PATCH']
]
['{"name":"Joe"}', '{"name":[1]}', '{}', '["name"]', '0', 'false', 'true', 'null',
 '"name"', '"surname"', '"other"', '{'].each do |body|
  cases << ['POST', '/hello', 'application/json', body]
end
puts JSON.generate(cases.map do |method, path, type, body, override|
  url = 'https://example.org' + path
  env = {'CONTENT_TYPE' => type, :input => body}
  env['HTTP_X_HTTP_METHOD_OVERRIDE'] = override if override
  response = app.request(method, url, env)
  [method, url, type, body, override, response.status, response.body]
end)
