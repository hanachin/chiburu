require 'json'
module Chiburu
  class << self
    attr_reader :app
    def run(app)
      @app = app
    end
  end
end
puts JSON.generate(%w[app saved class_entry method_entries core_scope].to_h do |fixture|
  rows = %w[upcase to_s].map do |method|
    load File.join(__dir__, "#{fixture}.rb")
    env = {'PATH_INFO'=>(method == 'upcase' ? '/Ada' : '/日本語'),'HTTP_X_METHOD'=>method}
    status, headers, parts = Chiburu.app.call(env)
    {env: env, status: status, headers: headers, body: parts.join}
  end
  [fixture, rows]
end)
