class PortArrayEdges
  def call(env)
    input = env['PATH_INFO'].to_s
    negative = begin
      input.split(',').shift(-1)
      'empty'
    rescue ArgumentError => error
      error.message
    end
    frozen = begin
      input.split(',').freeze.reverse!
      'same'
    rescue FrozenError
      'frozen'
    end
    [200, {}, [negative + '|' + frozen]]
  end
end
Chiburu.run PortArrayEdges.new
