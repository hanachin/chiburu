require 'rack'
require 'rack/request'
require 'rack/utils'
class FormApp
  def call(env)
    attrs = Rack::Request.new(env).params
    [200, {}, [attrs['q'].to_s + '|' + attrs['post']['body'] + '|' + attrs['items'][1]['name']]]
  end
end
Chiburu.run FormApp.new
