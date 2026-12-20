# frozen_string_literal: true

class Host::Rack::Boundary::Multipart
  def self.parse(input, length, type, info, empty, byte_limit)
    return empty unless type && type.downcase.start_with?('multipart/')
    part_limit = ::Rack::Utils.multipart_total_part_limit
    consumed, pairs, failure = __decode(input, type, length, byte_limit || 0, part_limit || 0)
    if failure
      input.read(failure['consumed'])
      kind = failure['kind']
      message = failure['message']
      if kind == 'truncated'
        raise ::Rack::Multipart::EmptyContentError
      elsif kind == 'length'
        raise ::EOFError, message
      elsif kind == 'parts'
        raise ::Rack::Multipart::MultipartTotalPartLimitError, message
      elsif kind == 'boundary' || kind == 'size' || kind == 'unsupported'
        raise ::Rack::Multipart::Error, message
      else
        raise ::RuntimeError, message
      end
    end
    return empty unless pairs
    input.read(consumed)
    info.new(pairs, [])
  end
end
