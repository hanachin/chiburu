# frozen_string_literal: true

require 'openssl'
require 'base64'
require 'securerandom'

module SecureRandom
  def self.random_bytes(length = nil)
    __wit_random_bytes(length || 16)
  end

  def self.urlsafe_base64(length = nil, padding: false)
    __wit_urlsafe_base64(length || 16, padding)
  end
end

module Base64
  def self.strict_encode64(data)
    __wit_strict_encode(data)
  end

  def self.strict_decode64(data)
    __wit_strict_decode(data)
  rescue RuntimeError
    raise ArgumentError, "invalid base64"
  end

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

  def self.gcm_encrypt(key, iv, aad, data)
    __wit_aes_gcm_encrypt(key, iv, aad, data)
  end

  def self.gcm_decrypt(key, iv, aad, data)
    __wit_aes_gcm_decrypt(key, iv, aad, data)
  rescue RuntimeError
    raise Cipher::CipherError, "authentication failed"
  end

  class Digest
    attr_reader :name
    def initialize(name)
      @name = name
    end
  end

  class HMAC
    module BoundKey
      def self.digest(data)
        __wit_hmac_sha256(data)
      end
    end

    def self.digest(digest, key, data)
      name = digest.is_a?(String) ? digest : digest.name
      raise ArgumentError unless name == "SHA256"
      raise TypeError unless data.is_a?(String)
      return BoundKey.digest(data) if key.is_a?(Module) && key.equal?(BoundKey)

      OpenSSL.hmac_sha256(key, data)
    end
  end

  # Web Crypto authenticates an entire message. Buffer input in this
  # RubyState and release the result only after final succeeds.
  class Cipher
    class CipherError < OpenSSLError; end

    def initialize(name)
      case name
      when 'aes-256-gcm', 'AES-256-GCM' then @key_len = 32
      when 'aes-192-gcm', 'AES-192-GCM' then @key_len = 24
      when 'aes-128-gcm', 'AES-128-GCM' then @key_len = 16
      else raise RuntimeError, "unsupported cipher"
      end
    end

    def encrypt
      start(true)
    end

    def decrypt
      start(false)
    end

    def key=(key)
      raise TypeError unless key.is_a?(String)
      raise ArgumentError unless key.bytesize == @key_len
      @key = key.b
    end

    def iv_len=(length)
      raise ArgumentError unless length == 12
      length
    end

    def iv=(iv)
      raise TypeError unless iv.is_a?(String)
      raise ArgumentError unless iv.bytesize == 12
      @iv = iv.b
    end

    def random_iv
      self.iv = SecureRandom.random_bytes(12)
    end

    def auth_data=(data)
      raise TypeError unless data.is_a?(String)
      @aad = data.b
    end

    def auth_tag=(tag)
      raise TypeError unless tag.is_a?(String)
      raise CipherError if @encrypt || tag.bytesize != 16
      @tag = tag.b
    end

    def update(data)
      raise TypeError unless data.is_a?(String)
      raise CipherError unless @active
      @input << data.b
      "".b
    end

    def final
      raise CipherError unless @active && @key && @iv
      @active = false
      if @encrypt
        output = OpenSSL.gcm_encrypt(@key, @iv, @aad, @input)
        @tag = output.byteslice(-16, 16) || raise(CipherError)
        output.byteslice(0, output.bytesize - 16) || raise(CipherError)
      else
        raise CipherError unless @tag
        OpenSSL.gcm_decrypt(@key, @iv, @aad, @input + @tag)
      end
    end

    def auth_tag(length = 16)
      raise CipherError unless @encrypt && @tag && length == 16
      @tag.dup
    end

    private

    def start(encrypt)
      @encrypt = encrypt
      @active = true
      @key = @iv = @tag = nil
      @input = "".b
      @aad = "".b
      self
    end
  end
end
