class GrowingRequest
  def call(env)
    original = env['PATH_INFO']
    receiver = original + '?'
    Host::Stdio.write('prefix')
    first = receiver.public_send(env['HTTP_X_FIRST'])
    again = '!' + first
    second = again.public_send(env['HTTP_X_SECOND'])
    Host::Stdio.write('suffix')
    [201, {'content-type' => 'text/plain'}, ['<' + original + '|' + second + '>']]
  end
end
Chiburu.run(GrowingRequest.new)
