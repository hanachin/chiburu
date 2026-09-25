class Body
  def each
    yield "body\n"
  end

  def close
    @closed = true
  end
end

class BadBody
  def each
    raise "body failure"
  end

  def close
    @closed = true
  end
end

class App
  def call(env)
    path = env["PATH_INFO"]
    if path == "/raise"
      raise "application failure"
    elsif path == "/invalid"
      return [200]
    elsif path == "/close"
      return [200, {"content-type" => "text/plain"}, Body.new]
    elsif path == "/body-error"
      return [200, {"content-type" => "text/plain"}, BadBody.new]
    end

    @count = (@count || 0) + 1
    [201, {"content-type" => "text/plain", "x-test" => "restored"},
      [env["REQUEST_METHOD"], ":", path, ":", @count.to_s]]
  end
end

app = App.new
Chiburu.focus
Chiburu.run(app)
