class ResultRow
  attr_reader :fields
  def initialize(n)
    @fields = [n, 200]
  end
end

class Probe
  def choose(flag)
    return ResultRow.new(7) if flag
    return ResultRow.new(2)
  end
  def call(env)
    row = choose(env.key?('HTTP_X_SHIFT'))
    data = row.fields
    data[0] += 1
    [200, {}, [row.fields[0].to_s, ':', row.fields[1].to_s]]
  end
end
Chiburu.run Probe.new
