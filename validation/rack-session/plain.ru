# frozen_string_literal: true

require 'rack/session/cookie'

class Counter
  def call(env)
    raise unless ENV['SESSION_SCOPE'] == 'example' && ENV['SESSION_SCOPE'].frozen?
    raise if ENV['PATH']
    session = env.fetch('rack.session')
    if env.fetch('PATH_INFO') == '/reset'
      session.destroy
      return [200, {}, ['reset']]
    end
    session[:count] = session.fetch(:count, 0) + 1
    [200, {}, ["Count #{session[:count]}"]]
  end
end

run Rack::Session::Cookie.new(Counter.new, secret: 'fixture-only-' * 6)
