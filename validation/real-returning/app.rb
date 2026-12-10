class Returning412
  def call(env)
    value = env['PATH_INFO'] + '?'
    Host::Stdio.write('prefix')
    first = value.public_send(env['HTTP_X_FIRST'])
    next_value = '!' + first
    second = next_value.public_send(env['HTTP_X_SECOND'])
    Host::Stdio.write('suffix')
    [201, {'content-type' => 'text/plain'}, ['<' + second + '>']]
  end
end
Chiburu.run(Returning412.new)
