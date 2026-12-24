# frozen_string_literal: true

require_relative "settings"

class SettingsApp
  def call(env)
    value = Settings.get(env["PATH_INFO"].to_s)
    return [404, {}, ["missing"]] if value.nil?

    if env["PATH_INFO"] == "/repeat"
      return [200, {}, [value, Settings.get("/repeat").to_s]]
    end
    [200, {"content-type" => "text/plain"}, [value]]
  rescue RuntimeError
    [502, {}, ["unavailable"]]
  end
end

Chiburu.run SettingsApp.new
