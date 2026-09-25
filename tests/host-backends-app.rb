class App
  def call(env)
    value = Host.read("json://value", '{"name":"沖縄","numbers":[1,1.25],"flag":true,"none":null}')
    value["custom"] = Host.read("example://value", "Ruby")
    result = Host.read("json://text", value)
    [200, {"content-type" => "application/json"}, [result]]
  end
end
app = App.new
Chiburu.focus
Chiburu.run(app)
