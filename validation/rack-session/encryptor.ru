# frozen_string_literal: true

require 'rack/session/encryptor'
require 'chiburu/openssl'

class Envelope
  def initialize
    @codec = Rack::Session::Encryptor.new('test-key-only-' * 5, mode: :v2, serialize_json: true, purpose: 'test')
  end

  def call(env)
    text = env['QUERY_STRING']
    if env['PATH_INFO'] == '/encrypt'
      [200, {}, [@codec.encrypt({'title' => text})]]
    else
      message = @codec.decrypt(text)
      if message.is_a?(Hash) && (title = message['title']).is_a?(String)
        [200, {}, [title]]
      else
        [400, {}, ['invalid']]
      end
    end
  rescue Rack::Session::Encryptor::Error
    [400, {}, ['invalid']]
  end
end

run Envelope.new
