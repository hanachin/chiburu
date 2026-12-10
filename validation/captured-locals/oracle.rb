# frozen_string_literal: true
require 'json'
module Chiburu
  def self.run(_) = nil
end
require_relative 'app'
app = CaptureProbe.new
rng = Random.new(477)
inputs = [[10,99,3], [10,-831,3], [0,0,0], [-1,1,-2], [2**31-1, -(2**31), 2**31-1],
          [-(2**31),2**31-1,-(2**31)]]
10.times { inputs << Array.new(3) { rng.rand(-(2**31)...2**31) } }
tests = %w[once advance exchange local].each_with_index.flat_map do |entry, index|
  inputs.map do |a,b,c|
    args = index == 2 ? [a,b,c] : [a,b]
    status, headers, body = app.call({'A'=>a.to_s, 'B'=>b.to_s, 'C'=>c.to_s, 'PATH_INFO'=>'/'+entry})
    {entry: index, args: args, result: app.public_send(entry, *args).map(&:to_s), status: status, headers: headers, body: body.join}
  end
end
puts JSON.generate(tests)
