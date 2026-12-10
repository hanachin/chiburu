class TraceApp
  def missing
    raise ArgumentError, 'trace message'
  end

  def inner
    missing
  rescue ArgumentError => error
    first = error.backtrace[0]
    raise if first
  end

  def call(_)
    inner
    [200, {}, ['unexpected']]
  rescue ArgumentError => error
    [200, {}, [error.message, "\n", error.backtrace.join("\n")]]
  end
end
Chiburu.run(TraceApp.new)
