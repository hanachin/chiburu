class RackExample
  def call(env)
    path = env["PATH_INFO"]
    if path == "/env"
      values = [env["REQUEST_METHOD"], env["SCRIPT_NAME"], path, env["QUERY_STRING"], env["SERVER_NAME"], env["SERVER_PORT"], env["SERVER_PROTOCOL"], env["rack.url_scheme"], env["CONTENT_TYPE"], env["CONTENT_LENGTH"], env["HTTP_X_TEST"], env["HTTP_CONTENT_TYPE"]]
      [200, {"content-type"=>"text/plain"}, [values.map { |v| v.nil? ? "<nil>" : v }.join("\n")]]
    elsif path == "/empty"
      [204, {}, []]
    else
      [200, {"content-type"=>"text/plain"}, ["hello", " rack"]]
    end
  end
end

class TestMiddleware
  def initialize(app); @app=app; end
  def call(env)
    result = @app.call(env)
    result[1]["x-middleware"] = "yes"
    result
  end
end

$APP = TestMiddleware.new(RackExample.new)
