# frozen_string_literal: true

require_relative 'generated/json'
class Host::JSON
  class TokenReader
    def initialize(tokens, symbolize_names)
      @tokens = tokens
      @at = 0
      @symbolize_names = symbolize_names
    end
    def take
      raise ArgumentError, 'JSON token underflow' if @at >= @tokens.length
      token=@tokens[@at]; @at+=1; token
    end
    def read(depth=0)
      raise ArgumentError, 'JSON nesting' if depth > 32
      token=take; kind=token['kind']; text=token['text']
      return nil if kind==0
      return false if kind==1
      return true if kind==2
      if kind==3
        raise RangeError, 'JSON integer range' if text.bytesize > 20
        value=text.to_i
        raise RangeError, 'JSON integer range' if value < -1152921504606846976 || value > 1152921504606846975
        return value
      end
      return text.to_f if kind==4
      return text if kind==5
      if kind==6
        result=[]
        while @at < @tokens.length && @tokens[@at]['kind']!=8
          result << read(depth+1)
        end
        raise ArgumentError, 'JSON container end' unless take['kind']==8
        return result
      end
      if kind==7
        result={}
        while @at < @tokens.length && @tokens[@at]['kind']!=8
          key=take
          raise ArgumentError, 'JSON object key' unless key['kind']==5
          name = key['text']
          name = name.to_sym if @symbolize_names
          result[name] = read(depth+1)
        end
        raise ArgumentError, 'JSON container end' unless take['kind']==8
        return result
      end
      raise ArgumentError, 'JSON token kind'
    end
    def finish; raise ArgumentError, 'JSON trailing tokens' unless @at==@tokens.length; end
  end
  def self.parse(text, symbolize_names = false)
    return __wit_parse_value(text) unless symbolize_names

    reader = TokenReader.new(parse_tokens(text), true)
    value = reader.read
    reader.finish
    value
  end
  def self.generate(value)
    __wit_generate_value(value)
  end
end
