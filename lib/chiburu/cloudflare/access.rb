# frozen_string_literal: true

module Cloudflare
  class Access
    def initialize(app)
      @app = app
    end

    if defined?(Chiburu)
      def self.identity(_env)
        __wit_get_identity
      end
    else
      def self.identity(env)
        identity = env.delete("chiburu.access_identity")
        return unless identity.is_a?(Hash)

        email = identity["email"]
        identity if email.is_a?(String) && !email.strip.empty?
      end
    end

    def call(env)
      env["cloudflare.identity"] = Access.identity(env)
      @app.call(env)
    end
  end
end
