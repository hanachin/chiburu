class StaticStringRepeat
  def call(env)
    value = env['PATH_INFO'].to_s
    count = (env['QUERY_STRING'].to_s.getbyte(0) || 0) - 65
    repeated = begin
      '海'.b * count
    rescue ArgumentError => error
      error.message
    end
    unit = value * 1
    copied = unit.dup
    unit.replace('changed')
    [200, {}, [[value * 3, copied, (value * 0).length.to_s, value, unit,
               repeated, ('x' * 5000).bytesize.to_s].join('|')]]
  end
end
Chiburu.run StaticStringRepeat.new
