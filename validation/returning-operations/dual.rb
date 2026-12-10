require 'uri'

class DualReturningOperations
  def self.call(env)
    input = env['PATH_INFO']
    return [400, {}, ['missing']] unless input
    [200, {}, [URI.decode_www_form_component(input), '/', input.swapcase]]
  end
end

Chiburu.run(DualReturningOperations)
