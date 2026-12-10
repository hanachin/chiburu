# Rack's CGI strings and request body are byte strings. Keep the original WIT
# codec/adapter unchanged and make this additional boundary explicit in Ruby.
class Host::Rack::Boundary
  def initialize(app)
    @app=app
  end
  def call(env)
    env.each do |key,value|
      env[key]=value.b if !key.include?('.') && value.is_a?(String)
    end
    env['rack.input']=Host::Rack::Input.new(env['rack.input'].read.b)
    @app.call(env)
  end
end
