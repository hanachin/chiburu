# frozen_string_literal: true

require "rack/session/encryptor"
require "chiburu/openssl"

module Rack
  module Session
    class Cookie
      # Inject a host key in the V2 constructor. The gem's initializer
      # requires the deployment secret as a String and slices it locally.
      # All message processing, including the HMAC call, stays in Rack.
      class BoundEncryptor < Encryptor::V2
        def initialize(purpose)
          @options = {serialize_json: true, pad_size: 32, purpose: purpose}
          @cipher_secret = OpenSSL::HMAC::BoundKey
          @serializer = JSON
        end
      end

      # Use Rack's key conversion, enumeration and mutation semantics. The
      # decrypted data and the options live only in the current RubyState.
      class SessionData < Abstract::SessionHash
        def self.codec(purpose)
          BoundEncryptor.new(purpose)
        end

        def initialize(req, data)
          @req = req
          @data = data
          @loaded = true
          @id = data["session_id"]
        end

        def exists?
          @id.is_a?(String)
        end

        def id
          @id = exists? ? @id : SecureRandom.urlsafe_base64(32)
        end

        def destroy
          clear
          @id = nil
        end

        def payload(renew)
          @id = nil if renew
          @data["session_id"] = id
          @data
        end
      end
    end
  end
end
