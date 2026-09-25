class App < Chiburu::App
  get "/users/new" do
    [200, {"content-type" => "text/plain"}, ["new"]]
  end
  get "/users/:id" do
    render label + request.params["id"]
  end
  post "/users/:id" do
    name = request.params["name"]
    if name.is_a?(String)
      render request.params["id"] + ":" + name, status: 201
    else
      render "name must be a String", status: 400
    end
  end
  delete "/users/:id" do
    [204, {}, []]
  end
  def label
    "user:"
  end
end
app = App.new
Chiburu.focus
Chiburu.run(app)
