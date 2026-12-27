# frozen_string_literal: true

require 'openssl'
require 'sinatra/base'

class SessionExample < Sinatra::Base
  set :session_secret, 'fixture-only-' * 6
  enable :sessions

  get '/hello/:name' do
    session[:count] = session.fetch(:count, 0) + 1
    "Hello #{params[:name]}! #{session[:count]}"
  end

  post '/count' do
    session.fetch(:count, 0).to_s
  end

  get '/reset' do
    session.destroy
    'reset'
  end
end

run SessionExample
