# frozen_string_literal: true
require 'json'

module Host
  module Stdio
    def self.write(message)
      Thread.current[:writes] << message
      message.bytesize
    end
  end
end

module Chiburu
  def self.run(app)
    paths = %w[/nil /send /__send__ /integer /false /inspect /inspect-raises /private /public-private /no-name /unknown /symbol /string /missing-handler /invalid-handler /block]
    cases = paths.to_h do |path|
      writes = Thread.current[:writes] = []
      status, headers, body = app.call('PATH_INFO' => path)
      [path, {status: status, headers: headers, body: body.join, writes: writes}]
    end
    puts JSON.pretty_generate(cases)
  end
end

require_relative 'app'
