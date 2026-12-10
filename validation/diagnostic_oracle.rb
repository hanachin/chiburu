# frozen_string_literal: true

require 'json'
require_relative '../compiler/ruby/host/application'
require_relative '../compiler/ruby/host/initialization_codec'

# Run the Rack boundary on CRuby with its declared WIT types.
class Host::Rack::ApplicationCodec
  CONTRACT = JSON.parse(File.read(File.join(__dir__, '../compiler/ruby/host/generated/application.json')))
  OPERATION = CONTRACT.fetch('operations').first

  def self.decode(bytes)
    ChiburuWIT::InitializationCodec.decode(OPERATION.fetch('params').fetch('request'), bytes)
  end

  def self.encode(response)
    ChiburuWIT::InitializationCodec.encode(OPERATION.fetch('result').fetch('args').first, response)
  end
end

class DiagnosticApp
  def initialize(name, row)
    @name, @host, @calls = name, row['host'], []
  end
  attr_reader :calls

  TIMESTAMP = JSON.parse(File.read(File.join(__dir__, '../src/contracts/timestamp.json')))
                  .fetch('operations').find { |op| op.fetch('name') == 'now' }.fetch('module')
  class InvalidFrame < StandardError; end
  class HostError < StandardError; end

  def now
    value = @host.fetch(@calls.size)
    @calls << {module: TIMESTAMP, name: 'now', hex: ''}
    raise HostError if value['status'] == 1
    raw = [value.fetch('hex', '')].pack('H*')
    raise InvalidFrame unless value.fetch('status', 0).zero? && !value.key?('pointer') &&
                              value.fetch('length', raw.bytesize) == 12 && raw.bytesize == 12
    seconds, nanos = raw.unpack('q<V')
    raise InvalidFrame unless (-(1 << 60)...(1 << 60)).cover?(seconds) && nanos < 1_000_000_000
    [seconds, nanos]
  end

  def call(env)
    x, y = env.values_at('X', 'Y').map { |v| v&.dup&.force_encoding(Encoding::UTF_8) }
    case @name
    when '363'
      [200, {'x-summary' => 'source-proof'}, [[7, 7, 7, 'initial', x, x == 'a' ? 11 : 22].join(':')]]
    when '364'
      a, b = x == 'a', y == 'b'
      original = (x || '').dup
      returned = a ? original : 'fresh'.dup
      returned.freeze
      parts = [a ? 7 : 13, [a ? 1 : nil, b ? 2 : nil].join(':'), x == 'n' ? nil : (x || '').length,
               (b ? 'L:' : 'R:') + (x || ''), b, original.frozen?, returned.frozen?]
      [200, {'x-join' => 'checked'}, [parts.join(';')]]
    when '365'
      total = ('A'..'F').each_with_index.sum { |k, i| 2*i + (env[k] == k.downcase ? 1 : 2) }
      value = env['G'] == 'g' ? nil : 0
      [200, {'x-inline' => 'checked'}, [[total, value, env['H'] == 'h', value&.to_s, value ? 't' : 'f'].join(';')]]
    when 'clock'
      first = now
      begin
        second = now
      rescue HostError
        return [503, {}, ['clock failed']]
      end
      [200, {}, [[first[0], second[0], first[1]].join(':')]]
    else
      raise "Unknown diagnostic #{@name}"
    end
  end
end

def raw_request(row)
  return [row.fetch('raw_hex')].pack('H*') if row.key?('raw_hex')
  fields = row.fetch('fields', [])
  body = [row.fetch('body', '')].pack('H*')
  fields.inject([fields.size].pack('V')) do |wire, pair|
    pair.each { |hex| bytes = [hex].pack('H*'); wire << [bytes.bytesize].pack('V') << bytes }
    wire
  end + [body.bytesize].pack('V') + body
end

name, path = ARGV
rows = JSON.parse(File.read(path)).map do |row|
  app = DiagnosticApp.new(name, row)
  status, hex = begin
    result = Host::Rack::Application.new(app).call(raw_request(row))
    [0, result.unpack1('H*')]
  rescue ArgumentError, RangeError, DiagnosticApp::HostError, DiagnosticApp::InvalidFrame
    [1, '']
  end
  {id: row.fetch('id'), status: status, hex: hex, calls: app.calls}
end
puts JSON.generate(rows)
