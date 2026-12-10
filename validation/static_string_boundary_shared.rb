class StaticStringBoundaryShared
  def call(env)
    source = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
    fields = source.split(',', -1)
    separator = fields.first
    return [200, {}, ['missing']] if separator.nil?
    text = 'base:' + separator
    copy = text.chomp(separator)
    text.chomp!(separator)
    separator.replace('later')
    [200, {}, [[text, copy, fields.first].join('|')]]
  end
end
Chiburu.run StaticStringBoundaryShared.new
