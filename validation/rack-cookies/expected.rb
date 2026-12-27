# frozen_string_literal: true

require 'json'
require 'rack/builder'
require 'rack/mock'

app = Rack::MockRequest.new(Rack::Builder.parse_file(File.join(__dir__, 'config.ru')))
url = 'https://example.org/'
cookies = [nil, 'theme=dark', 'other=x; theme=%E6%B2%96+%3B%3D', 'theme=first; theme=second',
           'theme=bad%2G+str', 'theme=', 'Theme=none', 'theme', 'other=x;theme=a=b']
cases = cookies.map do |header|
  res = app.get(url, header ? {'HTTP_COOKIE' => header} : {})
  [header, res.status, res.body]
end
response = app.post(url + 'theme')
puts JSON.generate([cases, [response.status, response['location'], response['set-cookie']]])
