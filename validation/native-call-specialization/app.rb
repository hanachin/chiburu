class Headers < Hash
end

class Reply
  def initialize(strip, body)
    @strip = strip
    @headers = Headers.new
    @headers["content-type"] = "text/plain"
    @headers["x-present"] = "yes"
    @body = [body]
    @status = 200
  end

  def finish
    if @strip
      @headers.delete("x-present")
      @headers["x-branch"] = "strip"
    else
      @headers["x-branch"] = "keep"
    end
    @headers["x-after"] = "done"
    [@status, @headers, @body]
  end

  def headers
    @headers
  end
end

class App
  def stripped(body)
    render(Reply.new(true, body))
  end

  def retained(body)
    render(Reply.new(false, body))
  end

  def render(reply)
    headers = reply.headers
    response = reply.finish
    headers["x-alias"] = "same"
    response
  end

  def call(env)
    body = env["PATH_INFO"]
    case env["REQUEST_METHOD"]
    when "POST"
      stripped(body)
    when "PUT"
      render(Reply.new(env["HTTP_X_STRIP"] == "yes", body))
    else
      retained(body)
    end
  end
end
Chiburu.run(App.new)
