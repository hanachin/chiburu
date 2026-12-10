class DefinedVariables
  @@present = nil

  def initialize
    @present = nil
  end

  def call(env)
    if env['PATH_INFO'] == '/split'
      pieces = env['QUERY_STRING'].b.split(/& */n, -1)
      return [200, {}, [pieces.join('/') + '/' + pieces[0].encoding.name]]
    end
    if env['PATH_INFO'] == '/raise'
      raise ArgumentError, 'comparison failure'
    end
    body = [defined?(@present), defined?(@missing).to_s, defined?(@@present), defined?(@@missing).to_s]
    [200, {}, [body.join('/')]]
  end
end
Chiburu.run(DefinedVariables.new)
