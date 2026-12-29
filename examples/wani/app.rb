require 'wani/core/safe_html'

Chiburu.export(:escape) do |text|
  Wani::Core::SafeHTML.escape(text)
end
