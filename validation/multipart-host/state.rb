# frozen_string_literal: true

require 'rack'

class MultipartState
  def call(env)
    input = env['rack.input']
    old = ['before']
    env['rack.tempfiles'] = old
    path = env['PATH_INFO']
    if path == '/partial'
      input.read(4)
    elsif path == '/zero'
      env['CONTENT_LENGTH'] = '0'
    end
    pairs = Rack::Multipart.parse_multipart(env, Rack::Multipart::ParamList)
    files = env['rack.tempfiles']
    tail = input.read
    [200, {}, [files.equal?(old).to_s, '|', files.equal?(Rack::Multipart::Parser::EMPTY.tmp_files).to_s, '|',
      files.empty?.to_s, '|', pairs ? pairs[0][1] : '-', '|', tail]]
  rescue Rack::Multipart::Error => error
    [400, {}, [error.message, '|', env['rack.tempfiles'].equal?(old).to_s, '|', input.read]]
  rescue Rack::Multipart::EmptyContentError => error
    [422, {}, [error.message, '|', env['rack.tempfiles'].equal?(old).to_s, '|', input.read]]
  rescue EOFError => error
    [411, {}, [error.message, '|', env['rack.tempfiles'].equal?(old).to_s, '|', input.read]]
  rescue Rack::Multipart::MultipartTotalPartLimitError => error
    [413, {}, [error.message, '|', env['rack.tempfiles'].equal?(old).to_s, '|', input.read]]
  end
end
Chiburu.run MultipartState.new
