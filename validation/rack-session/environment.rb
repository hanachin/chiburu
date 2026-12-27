# frozen_string_literal: true

class EnvLookup
  def call(env)
    env["rack.nil"] = nil
    env["rack.flag"] = false
    raise if env.fetch("rack.nil", true) || env.fetch("rack.flag") { true }

    key = "rack.cache"
    memo = env.fetch(key) { |k| env[k] = {} }
    memo.merge!(flag: "ok")
    raise unless env.fetch(key) { raise }[:flag] == "ok"
    missing = begin
      env.fetch("rack.absent")
    rescue KeyError
      "missing"
    end
    color = env.fetch("HTTP_COOKIE") { |name| name }
    env.delete("HTTP_COOKIE")
    [200, {}, [color + "/" + env.fetch("HTTP_COOKIE", "deleted") + "/" + missing]]
  end
end

Chiburu.run EnvLookup.new
