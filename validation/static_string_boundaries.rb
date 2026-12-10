class StaticStringBoundaries
  def call(env)
    source = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
    separator = env['QUERY_STRING'].to_s
    reversed = source.reverse
    chopped = source.chop
    chomped = source.chomp
    paragraph = source.chomp('')
    custom = source.chomp(separator)
    binary = source.b.reverse
    binary_edges = (binary.getbyte(0) || -1).to_s + ',' + (binary.getbyte(-1) || -1).to_s
    nil_separator = begin
      source.chomp(nil)
      'ok'
    rescue TypeError
      'type'
    end
    [200, {}, [[reversed, chopped, chomped, paragraph, custom, source, binary_edges, nil_separator].join('|')]]
  end
end
Chiburu.run StaticStringBoundaries.new
