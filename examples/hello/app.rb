class Hello
  def call(_env)
    [200, {"content-type" => "text/plain"}, ["Hello, Chiburu!\n"]]
  end
end

Chiburu.run(Hello.new)
