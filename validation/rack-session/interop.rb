# frozen_string_literal: true

require 'openssl'
require 'json'
require 'base64'
require 'securerandom'
require 'rack/session/encryptor'
require 'open3'

# Use the installed gem as the independent peer in both directions.
secret = 'test-key-only-' * 5
codec = Rack::Session::Encryptor.new(secret, serialize_json: true, purpose: 'test')
other = Rack::Session::Encryptor.new(secret, serialize_json: true, purpose: 'other')
message = {'title' => '沖縄', 'count' => 23, 'state' => [false, nil]}
payload = JSON.generate([codec.encrypt(message), other.encrypt(message)])
result, error, status = Open3.capture3(ENV.fetch('NODE', 'node'), File.join(__dir__, 'encryptor.mjs'),
                                      ARGV.fetch(0), stdin_data: payload)
raise error unless status.success?
JSON.parse(result).each do |wire, text|
  raise 'Rack cookie interop failed' unless codec.decrypt(wire) == {'title' => text}
end
puts 'Unmodified Rack::Session::Encryptor V2 JSON cookies matched in both directions'
