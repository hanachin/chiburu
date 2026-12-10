class VMTimeRoute
  def self.call(env)
    path = env['PATH_INFO']
    if path == '/local'
      Host::Stdio.write('before')
      text = Time.now.strftime('%Y-%m-%d %H:%M:%S')
      Host::Stdio.write('after')
      [200, {}, [text]]
    elsif path == '/iso'
      [200, {}, [Time.now.strftime('%Y-%m-%dT%H:%M:%S')]]
    else
      [200, {}, ['ready']]
    end
  end
end

Chiburu.run(VMTimeRoute)
