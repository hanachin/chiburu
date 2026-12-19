class Report
  KEYS = {'title' => :main, 'ref' => :notes}.freeze

  def read_rows(data)
    return unless data
    rows = data.tr("\n", '|')
    by_name = {}
    count = 0
    while (i = rows.index(':'))
      count += 1
      return if count > 4
      label = rows.slice!(0, i + 1)
      label.chomp!(':')
      label.strip!
      label.downcase!
      return unless (key = KEYS[label])
      if (j = rows.index('|'))
        text = rows.slice!(0, j)
        rows.slice!(0, 1)
      else
        text = rows
        rows = ''
      end
      (by_name[key] ||= []) << text
    end
    by_name
  end

  def call(env)
    input = env['HTTP_X_ROWS'].to_s.dup
    titles = read_rows(input)&.[](:main)
    first = titles ? titles.join(' / ') : '-'
    notes = read_rows(input)&.[](:notes)
    input.replace('title:updated')
    updated = read_rows(input)&.[](:main)
    [200, {}, [first, '/', notes ? notes.join('|') : '-', '/', updated ? updated.join('|') : '-']]
  end
end

Chiburu.run Report.new
