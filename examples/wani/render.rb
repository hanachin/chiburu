# frozen_string_literal: true

require 'chiburu/yaml'
require 'wani/core/parser'
require 'kramdown/utils/string_scanner'
require 'rouge'

Chiburu.export(:render) do |markdown|
  JSON.generate(Wani::Core::Parser.new.parse(markdown).to_h)
end
