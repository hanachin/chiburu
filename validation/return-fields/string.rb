class Probe
  def make(text)
    value = text.dup
    [value, value, 200]
  end
  def choose(flag)
    return make('set') if flag
    return make('none')
  end
  def call(env)
    pair = choose(env['HTTP_X_SHIFT'])
    pair[0].replace('changed')
    [200, {}, [pair[1], ':', pair[2].to_s]]
  end
end
Chiburu.run Probe.new
