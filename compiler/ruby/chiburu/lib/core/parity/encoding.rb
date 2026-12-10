# Chiburu's deliberately small String encoding profile.
class Encoding
  class CompatibilityError < EncodingError; end
  def initialize(name); @name=name; end
  def name; @name; end
  # The guest currently exposes only UTF-8, US-ASCII, and ASCII-8BIT, which
  # are all ASCII-compatible encodings and none are dummy encodings.
  def dummy?; false; end

  UTF_8=new('UTF-8').freeze
  US_ASCII=new('US-ASCII').freeze
  ASCII=US_ASCII
  BINARY=new('ASCII-8BIT').freeze
  ASCII_8BIT=BINARY
end

class String
  def encoding
    return Encoding::BINARY if __core_string_binary?
    __core_string_ascii? ? Encoding::US_ASCII : Encoding::UTF_8
  end

  def force_encoding(name)
    __core_string_mutable
    label=name.__core_type(Encoding) ? name.name : name.__to_str
    normalized=label.downcase
    if normalized=='utf-8'
      __core_string_force_encoding(false)
    elsif normalized=='us-ascii' || normalized=='ascii'
      __core_string_force_encoding(2)
    elsif normalized=='ascii-8bit' || normalized=='binary'
      __core_string_force_encoding(true)
    else
      raise ArgumentError, 'unknown encoding name - '+label
    end
    self
  end
end
