class Time
  def self.parse(text)
    'captured/' + text
  end
end

class EntryFallbackRoute
  def self.call(env)
    Host::Stdio.write('before')
    label = (env['PATH_INFO'] + '!').public_send(env['HTTP_X_METHOD'])
    date = Time.parse(env['PATH_INFO'])
    Host::Stdio.write('after')
    [200, {}, [label, '/', date]]
  end
end

Chiburu.run(EntryFallbackRoute)
