class RequestFields
  def call(env)
    key = "HTTP_" + env["QUERY_STRING"].to_s
    result = case env["PATH_INFO"]
    when "/skip"
      "ok"
    when "/any"
      field = env[env["QUERY_STRING"].to_s]
      field.is_a?(String) ? field : "other"
    when "/present"
      env.key?(key) ? "yes" : "no"
    when "/alias"
      value = env[key]
      if value && value.equal?(env["HTTP_X_FOO"])
        value.replace("changed".b)
        env["HTTP_X_FOO"]
      else
        "other"
      end
    when "/store"
      env[key] = "new"
      seen = env["HTTP_X_FOO"] || "missing"
      old = env.delete(key)
      seen + "/" + old.to_s + (env.key?(key) ? "+" : "-") + (env["HTTP_X_FOO"] || "deleted")
    when "/nil"
      env["HTTP_X_FOO"] = nil
      env.key?(key) && env[key].nil? ? "assigned" : "other"
    when "/clear"
      env.clear
      env.key?(key) || env.key?("rack.input") ? "present" : "gone"
    when "/literal"
      env["HTTP_X_FOO"] || "absent"
    else
      env[key] || "absent"
    end
    [200, {"content-type" => "text/plain"}, [result]]
  end
end

Chiburu.run RequestFields.new
