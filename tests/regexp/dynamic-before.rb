class App
  PATTERN = Regexp.new('あ' + '(b+)', Regexp::IGNORECASE)
  def call(env)
    [200, {'content-type' => 'text/plain'}, [PATTERN.match?('前あBB後') ? 'yes' : 'no']]
  end
end
app = App.new
Chiburu.focus
Chiburu.run(app)
