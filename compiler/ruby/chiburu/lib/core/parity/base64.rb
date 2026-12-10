# A compact Base64 API backed by Chiburu's existing pack/unpack codec.
# The strict decoder validates the alphabet, padding, and unused pad bits
# before invoking the shared lenient byte decoder.
module Base64
  def encode64(data)
    data.__to_str.__vm_base64_encode_lines(45)
  end

  def strict_encode64(data)
    data.__to_str.__vm_base64_encode
  end

  def decode64(data)
    data.__to_str.__vm_base64_decode_text(0)
  end

  def strict_decode64(data)
    text = data.__to_str
    __base64_validate_strict(text)
    text.__vm_base64_decode_text(0)
  end

  def urlsafe_encode64(data, padding: true)
    encoded = data.__to_str.__vm_base64_encode
    output = ''
    index = 0
    while index < encoded.bytesize
      byte = encoded.getbyte(index)
      if byte == 43
        output << '-'
      elsif byte == 47
        output << '_'
      elsif byte != 61 || padding
        output << byte.chr
      end
      index += 1
    end
    output
  end

  def urlsafe_decode64(data)
    text = data.__to_str
    normalized = ''
    index = 0
    while index < text.bytesize
      byte = text.getbyte(index)
      if byte == 45
        normalized << '+'
      elsif byte == 95
        normalized << '/'
      else
        normalized << byte.chr
      end
      index += 1
    end
    remainder = normalized.bytesize
    remainder -= 4 while remainder >= 4
    raise ArgumentError, 'invalid base64' if remainder == 1
    has_padding = normalized.include?('=')
    raise ArgumentError, 'invalid base64' if has_padding && remainder != 0
    normalized << '=' * (4 - remainder) if remainder > 0
    __base64_validate_strict(normalized)
    normalized.__vm_base64_decode_text(0)
  end

  def __base64_validate_strict(text)
    length = text.bytesize
    remainder = length
    remainder -= 4 while remainder >= 4
    raise ArgumentError, 'invalid base64' unless remainder.zero?
    padding = 0
    index = 0
    while index < length
      byte = text.getbyte(index)
      if byte == 61
        padding += 1
        raise ArgumentError, 'invalid base64' if padding > 2 || index < length - 2
      else
        valid = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) ||
          (byte >= 48 && byte <= 57) || byte == 43 || byte == 47
        raise ArgumentError, 'invalid base64' unless valid && padding == 0
      end
      index += 1
    end
    if padding == 2
      raise ArgumentError, 'invalid base64' if length < 4 || text.getbyte(length - 2) != 61 || (base64_digit(text.getbyte(length - 3)) & 15) != 0
    elsif padding == 1
      raise ArgumentError, 'invalid base64' if length < 4 || (base64_digit(text.getbyte(length - 2)) & 3) != 0
    end
    true
  end

  def base64_digit(byte)
    return byte - 65 if byte >= 65 && byte <= 90
    return byte - 97 + 26 if byte >= 97 && byte <= 122
    return byte - 48 + 52 if byte >= 48 && byte <= 57
    return 62 if byte == 43
    return 63 if byte == 47
    -1
  end

  module_function :encode64, :strict_encode64, :decode64, :strict_decode64,
    :urlsafe_encode64, :urlsafe_decode64, :__base64_validate_strict, :base64_digit
end
