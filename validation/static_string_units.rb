class StaticStringUnits
  def call(env)
    source = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
    bytes = source.bytes
    characters = source.chars
    ordinal = begin
      source.ord.to_s
    rescue ArgumentError => error
      error.message
    end
    points = begin
      values = source.codepoints
      "#{values.length},#{values[0]},#{values[-1]}"
    rescue ArgumentError => error
      error.message
    end
    [200, {}, [
      source.chr, "|", "#{bytes.length},#{bytes[0]},#{bytes[-1]}", "|",
      "#{characters.length},", characters[0].to_s, ",", characters[-1].to_s,
      "|", ordinal, "|", points
    ]]
  end
end
Chiburu.run StaticStringUnits.new
