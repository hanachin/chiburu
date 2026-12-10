# frozen_string_literal: true
require 'json'
require 'digest'
module Chiburu
  def self.run(_) = nil
end
module Host
  module Stdio
    def self.write(_) = nil
  end
end
require_relative 'rack'
require_relative 'array'
app = GrowingRequest.new
inputs = [0, 16107, 32768, 65535, 65536, 65537, 131073, 262147, 500003]
rack = inputs.product(%w[to_s upcase]).map do |length, op|
  text = Array.new(length) { |i| 97 + (i*17 + (i>>8)) % 26 }.pack('C*')
  status, headers, body = app.call({'PATH_INFO'=>text,'HTTP_X_FIRST'=>op,'HTTP_X_SECOND'=>op})
  {n:length, op:op, status:status, headers:headers, size:body.join.bytesize, sha256:Digest::SHA256.hexdigest(body.join)}
end
values = [-(2**31),2**31-1,0,-1] + Array.new(92) { |i| i*i*37-77 }
aliases = AliasProbe.new
pair = nil
values.each { |n| pair = aliases.exercise(n); raise unless pair[0].equal?(pair[1]) }
puts JSON.generate({rack:rack,values:values,expected:pair.first})
