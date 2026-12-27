# frozen_string_literal: true

require 'sinatra/base'
require 'json'

class DispatchExample < Sinatra::Base
  enable :method_override

  patch '/notes/:id' do
    title = params[:title]
    halt 422, 'empty' if title.to_s.strip.empty?
    "#{params[:id]}:#{title}"
  end

  delete '/notes/:id' do
    status 204
  end

  post '/hello' do
    content_type :json
    payload = JSON.parse(request.body.read)
    name = payload['name']
    halt 422 unless name.is_a?(String)
    JSON.generate(greeting: "Hello #{name}!")
  rescue TypeError
    halt 400, 'invalid index'
  rescue NoMethodError
    halt 400, 'missing method'
  end

  error JSON::ParserError do
    status 400
    JSON.generate(error: 'bad_json')
  end
end

run DispatchExample
