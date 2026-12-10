class FixedDispatchRoute
  def self.prepare
    $fixed_items = [8]
  end

  def self.call(env)
    $fixed_items.push(9)
    value = (env['PATH_INFO'] + '!').public_send('re' + 'verse')
    [200, {}, [value, '/', $fixed_items[-1].to_s]]
  end
end

FixedDispatchRoute.prepare
Chiburu.run(FixedDispatchRoute)
