# frozen_string_literal: true
module ChiburuPrototype
  # Trusted host contract. Optional HTTP/CGI entries may be absent (Hash#[] => nil).
  # No host-value checks are emitted. Unknown extension/IO keys remain unknown.
  module RackEnvTypes
    REQUIRED_STRING = %w[PATH_INFO REQUEST_METHOD SCRIPT_NAME QUERY_STRING SERVER_NAME SERVER_PORT rack.url_scheme].freeze
    OPTIONAL_STRING = %w[CONTENT_TYPE CONTENT_LENGTH REMOTE_ADDR REMOTE_HOST REMOTE_USER AUTH_TYPE].freeze
    def self.lookup(key)
      return [:string] if REQUIRED_STRING.include?(key)
      return [:string,:nil] if OPTIONAL_STRING.include?(key) || (key.is_a?(String) && key.start_with?('HTTP_'))
      [:unknown]
    end
  end
end
