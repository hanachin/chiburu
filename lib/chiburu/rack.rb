# frozen_string_literal: true

class Chiburu
  module Rack
    def self.stub_unsupported_classes
      require_relative "rack/unsupported_session"
    end
  end
end
