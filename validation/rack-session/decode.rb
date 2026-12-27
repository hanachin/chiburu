# frozen_string_literal: true

require 'rack/session/encryptor'

# Verify every emitted cookie with Rack's own implementation on CRuby.
puts JSON.generate(JSON.parse($stdin.read).map do |secret, wire|
  coder = Rack::Session::Encryptor.new(secret, serialize_json: true, purpose: '')
  coder.decrypt(wire)
end)
