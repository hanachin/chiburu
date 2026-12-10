class HeadersApp
  def call(env)
    case env["PATH_INFO"]
    when "/cookies"
      return [200, {"set-cookie" => ["a=1; Expires=Wed, 21 Oct 2037 07:28:00 GMT", "b=2"],
                    "x-empty" => [], "x-single" => "ok"}, []]
    when "/values"
      return [200, {"set-cookie" => (env["HTTP_X_VALUES"] || "").split("|")}, []]
    when "/scalar"
      return [200, {"set-cookie" => "a=1\nb=2"}, []]
    when "/element"
      return [200, {"set-cookie" => ["a=1\nb=2"]}, []]
    when "/conditional"
      return env["HTTP_IF_NONE_MATCH"] == '"v1"' ? [304, {}, []] : [200, {"etag" => '"v1"'}, ["ok"]]
    when "/body"
      return [200, {}, [env["rack.input"].read]]
    else
      return [200, {}, [env["HTTP_ACCEPT_LANGUAGE"] || "missing"]]
    end
  end
end
Chiburu.run(HeadersApp.new)
