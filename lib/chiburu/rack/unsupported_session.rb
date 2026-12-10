# frozen_string_literal: true

module Rack
  module Session
    unless const_defined?(:Cookie, false)
      class Cookie
        def initialize(*)
          raise NotImplementedError, "Cookie sessions are unavailable in Chiburu"
        end
      end
    end
  end
end
