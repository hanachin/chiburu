class StaticStringBoundaryEdits
  def call(env)
    source = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
    reversed = source.dup
    alias_to_reversed = reversed
    returned = reversed.reverse!
    returned.concat('!')
    chopped = source.dup
    chop_unchanged = chopped.chop!.nil?
    chomped = source.dup
    chomp_unchanged = chomped.chomp!.nil?
    frozen = source.dup.freeze
    reverse_frozen = begin
      frozen.reverse!
      'short'
    rescue FrozenError
      'frozen'
    end
    chop_frozen = begin
      frozen.chop!
      'ok'
    rescue FrozenError
      'frozen'
    end
    [200, {}, [[alias_to_reversed, chopped, chop_unchanged.to_s, chomped,
               chomp_unchanged.to_s, reverse_frozen, chop_frozen].join('|')]]
  end
end
Chiburu.run StaticStringBoundaryEdits.new
