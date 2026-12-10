class TextStorageCheck
  def call(env)
    s = env["QUERY_STRING"].to_s.dup.force_encoding(Encoding::UTF_8)
    case env["PATH_INFO"]
    when "/length"
      out = [s.length, s.bytesize, s.valid_encoding?, s.ascii_only?].join("|")
    when "/copy"
      d = s.dup
      out = [d == s, (d + s).length, d.strip.bytesize].join("|")
    when "/text"
      joined = (s + "!")[0, 2]
      out = [joined, ("?" + s)[-1], s[1, 0], s[1] == "🍓", s[99_999]].join("|")
    when "/slice"
      part = s.byteslice(0, 1)
      out = [part.getbyte(0), part.bytesize, part.valid_encoding?, part.encoding.name].join("|")
    when "/mutate"
      d = s.dup
      a = d
      d.setbyte(0, 255)
      out = [s.getbyte(0), a.getbyte(0), d.valid_encoding?, s.valid_encoding?].join("|")
    when "/binary"
      d = s.dup.force_encoding(Encoding::BINARY)
      out = [d.length, d.bytesize, d.getbyte(-1), s.encoding.name].join("|")
    when "/ascii-gsub"
      escaped = s.b.gsub(/[&<>]/, {"&" => "&amp;", "<" => "&lt;", ">" => ""})
      out = escaped.force_encoding(Encoding::UTF_8)
    when "/ascii-gsub-bang"
      binary = s.b
      alias_of_binary = binary
      returned = binary.gsub!(/[&<>]/, {"&" => "&amp;", "<" => "&lt;", ">" => ""})
      match = $~
      span = match ? [match.begin(0), match.end(0), $&].join(",") : "no-match"
      return [200, {}, [returned.nil?.to_s, "|", binary.encoding.name, "|",
                        span, "|", alias_of_binary, "|", s.b]]
    when "/ascii-gsub-size"
      binary = s.b
      binary.gsub!(/[&<>]/, {"&" => "&amp;", "<" => "&lt;", ">" => ""})
      out = [binary.bytesize, binary.force_encoding(Encoding::UTF_8).length].join("|")
    when "/binary-gsub"
      out = s.b.gsub(/[&]/, {"&" => "\xFF".b})
    else
      out = s
    end
    [200, {}, [out]]
  end
end
Chiburu.run TextStorageCheck.new
