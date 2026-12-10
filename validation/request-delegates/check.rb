# frozen_string_literal: true

require 'tmpdir'
require_relative '../rack_release'
require_relative 'layers'

Dir.mktmpdir('chiburu-delegates') do |dir|
  source = +<<~RB
    class Endpoint
      def call(env)
        raise ArgumentError, "stopped" if env["PATH_INFO"] == "/raise"
        [200, {"content-type" => "text/plain"}, ["ok"]]
      end
    end
  RB
  source << RequestDelegates.chain(16, 'Endpoint.new')
  source << <<~RB
    class Outer
      def initialize(inner)
        @inner = inner
      end
      def call(env)
        env["HTTP_X_FEATURE_3"] = "on" if env["PATH_INFO"] == "/rewrite"
        @inner.call(env)
      rescue ArgumentError
        [409, {}, ["stopped"]]
      end
    end
    Chiburu.run(Outer.new(app))
  RB
  app = File.join(dir, 'app.rb')
  File.write(app, source)
  profile = File.join(dir, 'profile.json')
  release = RackRelease.build(app, File.join(dir, 'build'),
    environment: {'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile,
                  'CHIBURU_BLOCK_VERSION_LIMIT' => '1', 'CHIBURU_BLOCK_VERSION_POLICY' => 'selective'})
  visits = JSON.parse(File.read(profile)).fetch('passes').map { |row| row.fetch('visits') }
  raise "Nested request delegates exceeded 2,000 visits (#{visits.sum})" if visits.sum > 2000
  system(ENV.fetch('NODE', 'node'), File.join(__dir__, 'check.mjs'), release, exception: true)
  puts "Delegate analysis visits per pass: #{visits.join(', ')}"
end
