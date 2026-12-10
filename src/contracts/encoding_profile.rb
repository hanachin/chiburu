# frozen_string_literal: true
# Definitions formerly supplied only by the Sinatra snapshot preparation.
# These are the same exception hierarchy and supported encoding profile.
class IOError < StandardError; end
class EOFError < IOError; end
class FrozenError < RuntimeError; end
class File
  NULL = '/dev/null'.freeze unless const_defined?(:NULL, false)
end
class Encoding
  def ascii_compatible?
    name == 'UTF-8' || name == 'US-ASCII' || name == 'ASCII-8BIT'
  end
end

