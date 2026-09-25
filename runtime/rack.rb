# Internal Rack runtime. Host resources are VM primitives exposed through Host.
module Host
end

RUBY_ENGINE = "chiburu"
RUBY_VERSION = "4.0.0"

module Chiburu
  # Specialization boundary. Ordinary execution continues and returns nil.
  def self.focus
    nil
  end

  def self.run(app)
    env = Host.read("rack://env")
    result = app.call(env)
    raise TypeError, "Rack response must be a three-element Array" unless result.is_a?(Array) && result.size == 3
    body = result[2]
    begin
      raise TypeError, "Rack enumerable body required" unless body.respond_to?(:each)
      if body.is_a?(Array)
        Host.write("rack://response", result)
      else
        Host.write("rack://response/status", result[0])
        Host.write("rack://response/headers", result[1])
        body.each { |part| Host.write("rack://response/body", part) }
      end
    ensure
      body.close if body.respond_to?(:close)
    end
  end
end
