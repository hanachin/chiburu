class TextStorageCheck
  def call(env)
    s = env["QUERY_STRING"].to_s.dup.force_encoding(Encoding::UTF_8)
    case env["PATH_INFO"]
    when "/mixed"
      return [200, {}, ["<", s, "\xFF".b, s, ">"]] if s.ascii_only?
      return [200, {}, ["<", s, "/", s, ">"]]
    when "/staged"
      return [200, {}, ["1", s, "2", s, "3", s, "4", s]]
    when "/edit"
      header = "valid".dup
      header.setbyte(0, 255)
      return [200, {header => s}, []]
    when "/length"
      out = [s.length, s.bytesize, s.valid_encoding?, s.ascii_only?].join("|")
    when "/copy"
      d = s.dup
      out = [d == s, (d + s).length, d.strip.bytesize].join("|")
    when "/trim"
      d = s.dup
      d.strip!
      binary = s.b.strip
      out = [s.lstrip, s.rstrip, s.strip, binary.bytesize, binary.encoding.name, d, s].join("|")
    when "/text"
      joined = (s + "!")[0, 2]
      out = [joined, ("?" + s)[-1], s[1, 0], s[1] == "🍓", s[99_999]].join("|")
    when "/chain"
      out = "始[" + s + "]:" + s + ":🍓"
    when "/chain-alias"
      prefix = s + ":"
      saved = prefix.dup
      out = prefix + s + "|" + saved
      prefix.setbyte(0, 33)
      return [200, {}, [saved, out, prefix]]
    when "/chain-mutate"
      input = s + "x"
      before = "[" + input + "]"
      input.setbyte(0, 65)
      out = before + ":" + input
    when "/chain-byte"
      out = "A" + s + "B" + "\xFF".b.force_encoding(Encoding::UTF_8) + "!"
    when "/slice"
      part = s.byteslice(0, 1)
      out = [part.getbyte(0), part.bytesize, part.valid_encoding?, part.encoding.name].join("|")
    when "/mutate"
      d = s.dup
      a = d
      d.setbyte(0, 255)
      out = [s.getbyte(0), a.getbyte(0), d.valid_encoding?, s.valid_encoding?].join("|")
    when "/retag"
      first = s.getbyte(0)
      copy = s.dup
      ascii = copy.force_encoding(Encoding::US_ASCII)
      out = [first, ascii.length, ascii.valid_encoding?, ascii.ascii_only?,
             ascii.b.length, copy.force_encoding(Encoding::UTF_8).length, s.valid_encoding?].join("|")
    when "/retag-valid"
      # Observe the same string through a container after each encoding change.
      fields = {"text" => s}
      s.force_encoding(Encoding::US_ASCII)
      ascii = fields["text"].valid_encoding?
      s.force_encoding(Encoding::BINARY)
      binary = fields["text"].valid_encoding?
      s.force_encoding(Encoding::UTF_8)
      out = [ascii, binary, fields["text"].valid_encoding?, s.bytesize].join("|")
    when "/retag-edit"
      saved = s.dup
      s.force_encoding(Encoding::BINARY)
      s.setbyte(0, 255)
      s.force_encoding(Encoding::UTF_8)
      out = [s.valid_encoding?, saved.valid_encoding?, s.getbyte(0)].join("|")
    when "/range"
      out = [s[1..-2], s[-2...-1], s[1..0], s[0..-1].bytesize].join("|")
    when "/spans"
      whole = s.byteslice(0, s.bytesize)
      empty = s.byteslice(s.bytesize, 1)
      out = [whole.bytesize, whole.valid_encoding?, empty.bytesize, empty.valid_encoding?].join("|")
    when "/byte-access"
      binary = s.b
      part = binary.byteslice(1, 3)
      out = [binary.getbyte(0), binary.getbyte(-1), s.getbyte(2), part, part.encoding.name].join("|")
    when "/resident"
      offset = s.index("b")
      out = [offset, s.byteslice(1, 5), s[1..5]].join("|")
    when "/rejoin"
      a = s.byteslice(0, 2)
      b = s.byteslice(2, s.bytesize)
      return [400, {}, []] unless a && b
      joined = a + b
      out = [a.valid_encoding?, b.valid_encoding?, joined.valid_encoding?, joined.length, joined == s].join("|")
    when "/read-gsub"
      first = s.getbyte(0)
      escaped = s.b.gsub(/[&]/, {"&" => "&amp;"})
      out = [first, escaped.force_encoding(Encoding::UTF_8).length, s.getbyte(-1)].join("|")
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
