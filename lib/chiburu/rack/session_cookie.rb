# frozen_string_literal: true

require "openssl"
require "rack/session/abstract/id"
require "json"
require "base64"
require "securerandom"

module Rack
  module Session
    class Cookie
      # Loading the default store does not activate request-time primitives.
      autoload :SessionData, "chiburu/rack/session_data"

      def initialize(app, options = {})
        # Silently ignoring a custom codec, expiry or key rotation changes
        # which cookies the application trusts.
        if options.key?(:coder) || options.key?(:secrets) || options.key?(:legacy_hmac_secret) ||
           options.key?(:expire_after) || options.key?(:max_age) || options[:serialize_json] == false
          raise ArgumentError, "unsupported cookie session options"
        end
        @app = app
        @key = options.fetch(:key, "rack.session")
        @codec = SessionData.codec(options.fetch(:key, ""))
        @defaults = {path: "/", httponly: true, secure: false}.merge(options)
        @defaults.delete(:secret)
      end

      def load_cookie(cookies)
        cookie = cookies[@key].to_s
        return if cookie.empty? || cookie.bytesize > 4096
        data = @codec.decrypt(cookie)
        data if data.is_a?(Hash)
      rescue Encryptor::Error, JSON::ParserError
        nil
      end

      def call(env)
        req = Request.new(env)
        data = load_cookie(req.cookies) || {}
        session = SessionData.new(req, data)
        options = @defaults.dup
        env["rack.session"] = session
        env["rack.session.options"] = options
        status, headers, body = @app.call(env)
        if !options[:skip] && (!options[:secure] || req.ssl?)
          if options[:drop]
            Utils.delete_set_cookie_header!(headers, @key, options)
          elsif !options[:defer] || options[:renew]
            wire = @codec.encrypt(session.payload(options[:renew]))
            raise ArgumentError if @key.bytesize + 1 + Utils.escape(wire).bytesize > 4096
            options[:value] = wire
            Utils.set_cookie_header!(headers, @key, options)
          end
        end
        [status, headers, body]
      end
    end
  end
end
