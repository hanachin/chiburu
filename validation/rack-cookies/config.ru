# frozen_string_literal: true

require 'sinatra/base'

class CookieExample < Sinatra::Base
  get '/' do
    request.cookies.fetch('theme', 'light')
  end

  post '/theme' do
    response.set_cookie('theme', value: 'dark', path: '/', httponly: true, same_site: :lax)
    redirect '/', 303
  end
end

run CookieExample
