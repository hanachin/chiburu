# frozen_string_literal: true

# Sinatra::IndifferentHash compares Ruby versions while its class is loaded.
require "rubygems/version"
require "sinatra/base"
# Sinatra::Helpers#body checks Rack::Files::BaseIterator for ordinary responses.
require "rack/files"
