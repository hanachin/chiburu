class Settings
  def enabled?
    true
  end

  def disabled?
    false
  end

  def unset
    nil
  end
end

class App
  def call(env)
    settings = Settings.new
    result = 0
    16.times do
      result += 1 if settings.enabled?
      result += 2 if settings.disabled?
      result += 4 if settings.unset
    end
    [200, {}, [result.to_s]]
  end
end

Chiburu.run(App.new)
