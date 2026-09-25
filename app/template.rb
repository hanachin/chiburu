class App
  def call(env)
    [200, {"content-type" => "text/plain; charset=utf-8"}, ["Hello from Chiburu!\n"]]
  end
end

app = App.new
Chiburu.focus
Chiburu.run(app)
