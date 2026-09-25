module Chiburu
  class Request
    def initialize(env)
      @env = env
    end
    def params
      @env["chiburu.params"]
    end
  end

  class App
    def self.handlers
      @handlers ||= {}
    end

    def self.route(method, pattern, &block)
      raise ArgumentError, "route requires a pathname and block" unless pattern.is_a?(String) && block
      patterns = handlers[method]
      unless patterns
        patterns = {}
        handlers[method] = patterns
      end
      raise ArgumentError, "duplicate route" if patterns[pattern]
      patterns[pattern] = block
    end

    def self.get(pattern, &block); route("GET", pattern, &block); end
    def self.post(pattern, &block); route("POST", pattern, &block); end
    def self.put(pattern, &block); route("PUT", pattern, &block); end
    def self.patch(pattern, &block); route("PATCH", pattern, &block); end
    def self.delete(pattern, &block); route("DELETE", pattern, &block); end
    def self.head(pattern, &block); route("HEAD", pattern, &block); end
    def self.options(pattern, &block); route("OPTIONS", pattern, &block); end

    def call(env)
      @env = env
      @request = nil
      patterns = self.class.handlers[env["REQUEST_METHOD"]]
      handler = patterns && patterns[env["chiburu.route_pattern"]]
      return [404, {"content-type" => "text/plain"}, ["Not Found"]] unless handler
      instance_exec(&handler)
    ensure
      @request = nil
      @env = nil
    end

    def request
      @request ||= Request.new(@env)
    end

    def render(body, status: 200, content_type: "text/html; charset=utf-8", headers: {})
      [status, {"content-type" => content_type}.merge(headers), [body]]
    end
  end
end
