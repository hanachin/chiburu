require 'rack'
Rack::Request
Rack::Multipart::ParamList

class MultipartApp
  def call(env)
    path = env['PATH_INFO']
    input = env['rack.input']
    if path == '/read'
      first = input.read(3)
      tail = input.read
      input.rewind
      return [200, {}, [first, '|', tail, '|', input.read]]
    end
    if path == '/copy'
      original = input.read
      copy = original.dup
      part = original.byteslice(5, 24)
      original.replace('changed')
      input.rewind
      return [200, {}, [original, '|', part, '|', copy, '|', input.read]]
    end
    return [200, {}, ['ignored']] unless path == '/form' || path == '/vars' || path == '/partial'
    input.read(5) if path == '/partial'
    request = Rack::Request.new(env)
    pairs = request.form_pairs
    marked = pairs.equal?(request.form_pairs)
    if path == '/vars' || path == '/partial'
      vars = env['rack.request.form_vars']
      eof = input.read(1)
      input.rewind
      return [200, {}, [vars || '-', '|', eof || '-', '|', input.read]]
    end
    pair = pairs[0]
    [200, {}, [marked ? 'cached|' : 'fresh|', pair ? pair[0] : '-', '|', pair ? pair[1] : '-']]
  rescue Rack::Multipart::Error
    [400, {}, ['invalid multipart']]
  end
end

Chiburu.run(MultipartApp.new)
