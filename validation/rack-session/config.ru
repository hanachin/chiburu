# frozen_string_literal: true

require 'openssl'
require 'sinatra/base'

class SessionExample < Sinatra::Base
  get '/hello/:name' do
    session[:count] = session.fetch(:count, 0) + 1
    "Hello #{params[:name]}! #{session[:count]}"
  end

  get '/reset' do
    session.destroy
    'reset'
  end
end

use Rack::Session::Cookie, secret: 'fixture-only-' * 6, serialize_json: true
run SessionExample
