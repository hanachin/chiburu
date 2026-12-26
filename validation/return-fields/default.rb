class Probe
  def make(n)
    data = [n, 200]
    table = Hash.new(data)
    table[:row] = data
    table
  end
  def choose(flag)
    return make(7) if flag
    return make(2)
  end
  def call(env)
    table = choose(env.key?('HTTP_X_SHIFT'))
    table[:missing][0] += 1
    [200, {}, [table[:row][0].to_s, ':', table[:row][1].to_s]]
  end
end
Chiburu.run Probe.new
