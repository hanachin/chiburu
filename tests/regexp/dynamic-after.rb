class App
  def call(env)
    pattern = Regexp.new('あ' + '(b+)', Regexp::IGNORECASE)
    [200, {'content-type' => 'text/plain'}, [pattern.match?('前あBB後') ? 'yes' : 'no']]
  end
end
app = App.new
Chiburu.focus
Chiburu.run(app)
