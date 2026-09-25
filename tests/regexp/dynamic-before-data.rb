class App
  PATTERN = Regexp.new('あ' + '(😀)(x)?')
  def call(env)
    match = PATTERN.match('前あ😀後')
    [200, {'content-type' => 'text/plain; charset=utf-8'}, [match[1] + ':' + match.byteoffset(0).join(',')]]
  end
end
app = App.new
Chiburu.focus
Chiburu.run(app)
