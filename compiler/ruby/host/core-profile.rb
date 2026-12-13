# frozen_string_literal: true
# Definitions formerly supplied only by the Sinatra snapshot preparation.
# Ruby exception classes and encoding descriptors used by captured libraries.
class IOError < StandardError; end
class EOFError < IOError; end
class SystemCallError < StandardError; end
module Errno
  class EMFILE < SystemCallError; end
end
class FrozenError < RuntimeError; end
class File
  NULL = '/dev/null'.freeze unless const_defined?(:NULL, false)
end
class Encoding
  # Libraries may use this descriptor as a constant or table key even when
  # the request path never transcodes ISO-2022-JP data.
  ISO_2022_JP = new("ISO-2022-JP").freeze unless const_defined?(:ISO_2022_JP)
  def dummy?
    equal?(ISO_2022_JP)
  end

  def self.name_list
    %w[ASCII-8BIT UTF-8 US-ASCII BINARY ASCII ISO-2022-JP]
  end
  def ascii_compatible?
    name == 'UTF-8' || name == 'US-ASCII' || name == 'ASCII-8BIT'
  end
end

