class BacktraceApp
  body = proc { raise ArgumentError, 'failure' }
  define_method(:first, body)
  define_method(:second, body)
  FIRST = instance_method(:first)
  SECOND = instance_method(:second)
  remove_method(:first)
  remove_method(:second)

  def call(env)
    case env['PATH_INFO']
    when '/first'
      FIRST.bind(self).call
    when '/second'
      SECOND.bind(self).call
    when '/block'
      [1].each { raise ArgumentError, 'failure' }
    end
  rescue ArgumentError => error
    [500, {}, [error.backtrace.join("\n")]]
  end
end

Chiburu.run(BacktraceApp.new)
