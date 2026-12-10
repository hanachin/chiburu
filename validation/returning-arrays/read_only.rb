class ReadOnlyArrays
  def call(env)
    a = [11, -40]
    label = (env['PATH_INFO'] + '?').public_send(env['HTTP_X_METHOD'])
    [200, {}, [a[-1].to_s, '/', label]]
  end
end
Chiburu.run(ReadOnlyArrays.new)
