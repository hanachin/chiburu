# frozen_string_literal: true

# Sinatra::IndifferentHash compares Ruby versions while its class is loaded.
require "rubygems/version"
require "sinatra/base"
# Sinatra::Helpers#body checks Rack::Files::BaseIterator for ordinary responses.
require "rack/files"

class Chiburu
  module Sinatra
    def self.resolve_lazy_route_states(app_class)
      resolve_lazy_patterns(app_class.routes)
    end

    def self.resolve_lazy_filter_states(app_class)
      resolve_lazy_patterns(app_class.filters)
    end

    def self.resolve_lazy_patterns(table)
      table.values.each do |entries|
        entries.each do |pattern, _, _|
          pattern.instance_eval { param_converters } if pattern.is_a?(Mustermann::AST::Pattern)
        end
      end
    end
  end
end
