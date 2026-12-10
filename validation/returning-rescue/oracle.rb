require 'json'
module Host
  module Stdio
    def self.write(text) = @writes << text
    def self.reset = @writes = []
    def self.writes = @writes
  end
end
module Chiburu
  def self.run(_) = nil
end
require_relative 'app'

paths = [ ['/Ada', 'to_s'], ['/ねこ', 'upcase'], ['/abi', 'no_such_selector'],
          ['/次', 'another_missing_selector'], ['/Ada', nil] ]
rows = paths.map do |path, selector|
  env = {'PATH_INFO' => path.b}
  env['HTTP_X_METHOD'] = selector if selector
  Host::Stdio.reset
  outcome = begin
    status, headers, body = ReturningRescue.new.call(env)
    {status:, headers:, body: body.join.force_encoding('UTF-8')}
  rescue StandardError => exception
    {error: exception.class.name}
  end
  {env: env.transform_values { |value| value.dup.force_encoding('UTF-8') }, outcome:, writes: Host::Stdio.writes}
end
puts JSON.generate(rows)
