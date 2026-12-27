# frozen_string_literal: true

class Chiburu
  module Rack
    # Older entry points call this before loading Rack. Session stores
    # now load through Rack's own require/autoload sites.
    def self.stub_unsupported_classes
      nil
    end
  end
end
