class AotMethodApp
  def call(env)
    text = env['PATH_INFO'] + ''
    result = text.public_send(env['HTTP_X_METHOD'])
    [200, {}, [result]]
  end
end

Chiburu.run(AotMethodApp.new)
