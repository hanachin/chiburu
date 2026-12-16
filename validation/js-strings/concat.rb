class TextConcatenation
  def tagged(input, tag)
    case tag
    when "UTF-8"
      input.dup.force_encoding(Encoding::UTF_8)
    when "US-ASCII"
      input.dup.force_encoding(Encoding::US_ASCII)
    else
      input.b
    end
  end

  def call(env)
    left = tagged(env["LEFT"], env["LEFT_ENCODING"])
    right = tagged(env["RIGHT"], env["RIGHT_ENCODING"])
    equal = left.eql?(right)
    result = left + right
    metadata = [equal, result.encoding.name, result.valid_encoding?, result.ascii_only?,
                result.length, result.bytesize].join("|")
    [200, {}, [metadata, "|", result.b]]
  rescue Encoding::CompatibilityError
    [400, {}, []]
  end
end

Chiburu.run TextConcatenation.new
