# frozen_string_literal: true

# Request primitives used by Ruby middleware. The deployment key never
# enters these calls. Cookie encryption has a separate host interface.
module SecureRandom
  def self.urlsafe_base64(length = nil, padding: false)
    __wit_urlsafe_base64(length || 16, padding)
  end
end

module Base64
  def self.urlsafe_decode64(text)
    __wit_decode_url(text.to_str)
  rescue RuntimeError
    raise ArgumentError, "invalid base64"
  end
end

module OpenSSL
  def self.fixed_length_secure_compare(left, right)
    raise ArgumentError unless left.bytesize == right.bytesize

    __wit_compare(left, right)
  end

  def self.hmac_sha256(key, data)
    __wit_hmac_sha256(key, data)
  end

  class Digest
    attr_reader :name
    def initialize(name)
      @name = name
    end
  end

  class HMAC
    def self.digest(digest, key, data)
      name = digest.is_a?(String) ? digest : digest.name
      raise ArgumentError unless name == "SHA256"

      OpenSSL.hmac_sha256(key, data)
    end
  end
end
