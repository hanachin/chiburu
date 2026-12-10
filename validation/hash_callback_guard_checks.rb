# frozen_string_literal: true

require_relative 'static_rack_checks'

cases = [['keep,drop', 'drop'], ['keep,drop', 'absent'], ['keep,drop', 'keep,drop']]
app = <<~'APP'
  module Sinatra
    class IndifferentHash < Hash
      def delete(key)
        super(convert_key(key))
      end

      private

      def convert_key(key)
        key.is_a?(Symbol) ? key.to_s : key
      end
    end
  end

  def call(env)
    @table = Sinatra::IndifferentHash.new
    table = @table
    env["PATH_INFO"].to_s.split(",").each { |key| table[key] = nil }
    source = {}
    env["QUERY_STRING"].to_s.split(",").each { |key| source[key] = nil }
    source.each { |key, _value| @table.delete(key) }
    [200, {}, [table.size.to_s, ":", table.key?("keep").to_s, ":", table.key?("drop").to_s]]
  end
APP

StaticRackChecks.compare('hash-callback-key-guard', cases, oracle: [:cruby, :mruby], body: app)
converting = app.sub('key.is_a?(Symbol) ? key.to_s : key', 'key.is_a?(String) ? "drop" : key')
StaticRackChecks.compare('hash-callback-converts-key', cases, oracle: [:cruby, :mruby], body: converting)
