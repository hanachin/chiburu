require 'json'
module Chiburu
  class << self
    attr_accessor :app
    alias run app=
  end
end
module Host
  module Stdio
    def self.write(bytes)
      $effects << bytes
      bytes.bytesize
    end
  end
end
require_relative 'app'

cases = [
  ['AOT health', '/health', false],
  ['AOT absent field', nil, false],
  ['VM binary', "/AbC\xff".b, false],
  ['VM UTF-8', '/AbÉß', true],
  ['VM ArgumentError', "/bad\xff".b, true],
]
puts JSON.generate(cases.map do |name, input, utf8|
  $effects = []
  env = input.nil? ? {} : {'PATH_INFO' => input.b}
  env['HTTP_X_UTF8'] = 'yes' if utf8
  status, headers, body = Chiburu.app.call(env)
  {name: name, input: input&.unpack1('H*'), utf8: utf8, status: status, headers: headers,
   body: body.join.unpack1('H*'), writes: $effects, loads: name.start_with?('VM') ? 1 : 0}
end)
