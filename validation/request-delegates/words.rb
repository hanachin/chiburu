class Words
  def split_words(source)
    return unless source
    text = source.tr(';', ',')
    pieces = []
    while (i = text.index(','))
      item = text.slice!(0, i + 1)
      item.chomp!(',')
      item.strip!
      pieces << item
    end
    pieces << text
    pieces
  end

  # Here the position is observable as a character count. A byte offset
  # would incorrectly drop one-character words such as "🌊".
  def short_words(source)
    return unless source
    text = source.tr(';', ',')
    pieces = []
    while (i = text.index(','))
      item = text.slice!(0, i + 1)
      item.chomp!(',')
      pieces << item unless i > 1
    end
    pieces
  end

  # The array must still observe mutations through the local variable.
  def stored_words(source)
    text = source.tr(';', ',')
    pieces = []
    while (i = text.index(','))
      item = text.slice!(0, i + 1)
      pieces << item
      item.chomp!(',')
      item.strip!
    end
    pieces << text
    pieces
  end

  def call(env)
    raw = env['HTTP_X_WORDS']
    text = raw.to_s.dup.force_encoding('UTF-8')
    words = split_words(text)
    bytes = short_words(raw)
    chars = short_words(text)
    stored = stored_words(text)
    [200, {}, [words.join('|'), '/', bytes ? bytes.join('|') : '-', '/', chars.join('|'), '/', stored.join('|')]]
  end
end

Chiburu.run Words.new
