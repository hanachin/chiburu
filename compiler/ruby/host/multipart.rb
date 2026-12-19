# frozen_string_literal: true

class Host::Rack::Boundary::Multipart
  def self.parse(input, length, type, info, empty)
    return empty unless type && type.downcase.start_with?('multipart/')
    consumed, pairs = __decode(input, type, length)
    return empty unless pairs
    input.read(consumed)
    info.new(pairs, [])
  end
end
