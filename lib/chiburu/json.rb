# frozen_string_literal: true

require_relative '../../runtime/host/json/guest'

module JSON
  class JSONError < StandardError; end
  class ParserError < JSONError; end
  class GeneratorError < JSONError; end

  def self.parse(source, options = {})
    raise TypeError, 'JSON source must be a String' unless source.is_a?(String)

    symbolize_names = false
    if options
      options.each do |name, value|
        raise ArgumentError, 'unsupported JSON.parse option' unless name == :symbolize_names
        symbolize_names = value
      end
    end

    begin
      Host::JSON.parse(source, symbolize_names)
    rescue RuntimeError, ArgumentError, RangeError => error
      raise ParserError, error.message
    end
  end

  def self.dump(value)
    generate(value)
  end

  def self.load(text)
    parse(text)
  end

  def self.generate(value, options = nil)
    raise ArgumentError, 'unsupported JSON.generate option' if options && !options.empty?

    begin
      Host::JSON.generate(value)
    rescue RuntimeError, ArgumentError, RangeError, TypeError => error
      raise GeneratorError, error.message
    end
  end
end
