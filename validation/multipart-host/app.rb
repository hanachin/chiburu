require 'rack'
Rack::Request
Rack::Multipart::ParamList

class MultipartApp
  def call(env)
    return [200, {}, ['ignored']] unless env['PATH_INFO'] == '/form'
    request = Rack::Request.new(env)
    pairs = request.form_pairs
    marked = pairs.equal?(request.form_pairs)
    pair = pairs[0]
    [200, {}, [marked ? 'cached|' : 'fresh|', pair ? pair[0] : '-', '|', pair ? pair[1] : '-']]
  rescue Rack::Multipart::Error
    [400, {}, ['invalid multipart']]
  end
end

Chiburu.run(MultipartApp.new)
