# frozen_string_literal: true

require_relative "../session_crypto"

module Rack
  module Session
    class Cookie
      # Use Rack's key conversion, enumeration and mutation semantics. The
      # decrypted data and the options live only in the current RubyState.
      class SessionData < Abstract::SessionHash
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

        def dump(renew)
          @id = nil if renew
          @data["session_id"] = id
          JSON.generate(@data)
        end
      end
    end
  end
end
