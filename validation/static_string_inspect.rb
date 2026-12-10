class StaticStringInspect
  def call(env)
    source = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
    [200, {}, [source.inspect]]
  end
end
Chiburu.run StaticStringInspect.new
