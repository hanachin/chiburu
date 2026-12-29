require 'wani/core/safe_html'

class Escape
  def call(env)
    [200, {}, [Wani::Core::SafeHTML.escape(env.fetch('PATH_INFO'))]]
  end
end

Chiburu.run(Escape.new)
