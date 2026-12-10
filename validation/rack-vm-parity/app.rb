require 'fiber'

class RuntimeParity
  def initialize
    @fiber = Fiber.current
    @visits = []
  end

  def call(env)
    if env['PATH_INFO'] == '/host-error'
      return [200, {}, [host_error]]
    end
    fiber = Fiber.current
    @visits << env['PATH_INFO']
    parts = env['QUERY_STRING'].b.split(/& */n, -1)
    at = 'aあ:b'.index(/:/, 1)
    matched = $~ && $~[0]
    missed = 'aあ:b'.index(/z/)
    cleared = $~.nil?
    [200, {}, [[fiber.equal?(Fiber.current), fiber.equal?(@fiber), @visits.join(','),
      parts[0], parts[0].encoding.name, parts[1], at, matched, missed, cleared].join('|')]]
  end
  def host_error
    begin
      Host::Stdio.write('probe')
    rescue RuntimeError
      raise
    end
  rescue RuntimeError => error
    error.message + '/' + error.backtrace.is_a?(Array).to_s
  end
end
Chiburu.run(RuntimeParity.new)
