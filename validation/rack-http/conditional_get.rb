require 'rack/conditional_get'

class ConditionalEndpoint
  def call(env)
    [200, {'etag' => '"v1"'}, ['ok']]
  end
end

Chiburu.run(Rack::ConditionalGet.new(ConditionalEndpoint.new))
