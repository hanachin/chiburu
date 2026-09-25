# CLI runtime. No Rack environment or response is loaded for this target.
module Host
end

RUBY_ENGINE = "chiburu"
RUBY_VERSION = "4.0.0"

def gets
  Host.read("stdin://")
end

def puts(*values)
  if values.empty?
    Host.write("stdout://", "\n")
  else
    index = 0
    while index < values.size
      value = values[index]
      if value.is_a?(Array)
        child = 0
        while child < value.size
          puts(value[child])
          child += 1
        end
      else
        text = value.nil? ? "" : value.to_s
        Host.write("stdout://", text)
        Host.write("stdout://", "\n") unless text.end_with?("\n")
      end
      index += 1
    end
  end
  nil
end

module Chiburu
  # The focus builder captures this boundary; ordinary builds return nil.
  def self.focus
    nil
  end

  def self.run(app)
    app.call(Host.read("argv://"))
    nil
  end
end
