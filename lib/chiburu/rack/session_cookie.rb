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
        @purpose = options.fetch(:key, "")
        @defaults = {path: "/", httponly: true, secure: false}.merge(options)
        @defaults.delete(:secret)
      end

      def self.load_cookie(cookie, purpose)
        # Percent decoding may yield arbitrary bytes. An encrypted V2
        # cookie is Base64, so reject non-ASCII before the WIT string lift.
        cookie = "" unless cookie.ascii_only?
        data = JSON.parse(__wit_open(cookie, purpose))
        raise TypeError unless data.is_a?(Hash)
        data
      end

      def self.save_cookie(text, purpose)
        __wit_seal(text, purpose)
      end

      def call(env)
        req = Request.new(env)
        data = Cookie.load_cookie(req.cookies[@key].to_s, @purpose)
        session = SessionData.new(req, data)
        options = @defaults.dup
        env["rack.session"] = session
        env["rack.session.options"] = options
        status, headers, body = @app.call(env)
        if !options[:skip] && (!options[:secure] || req.ssl?)
          if options[:drop]
            Utils.delete_set_cookie_header!(headers, @key, options)
          elsif !options[:defer] || options[:renew]
            options[:value] = Cookie.save_cookie(session.dump(options[:renew]), @purpose)
            Utils.set_cookie_header!(headers, @key, options)
          end
        end
        [status, headers, body]
      end
    end
  end
end
