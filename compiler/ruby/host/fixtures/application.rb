require_relative '../application'
class RackApp
  def call(env)
    body=env['rack.input'].read
    [201,{'content-type'=>'application/octet-stream','x-method'=>env['REQUEST_METHOD']},[body]]
  end
end
Chiburu.run(Host::Rack::Application.new(RackApp.new))
