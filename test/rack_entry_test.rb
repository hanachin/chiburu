# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/rack_entry'

class RackEntryTest < Minitest::Test
  def test_explicit_entry_runs_once_after_argument_evaluation
    api = Prism.parse_file(File.expand_path('../runtime/rack.rb', __dir__)).value.statements.body.last.location.slice
    app = <<~RB
      class App
        def call(env); [200, {}, []]; end
      end
      def make_app
        $events << :constructed
        App.new
      end
      Chiburu.run(make_app)
    RB
    source = "$events=[]\n" + api + "\n" + <<~RB + app
      module Chiburu
        module KV; end
        module Queue; end
        module Fetch; end
        module Access; end
      end
      module Host
        def self.read(path, *args)
          $events << :request if path == "rack://env"
          {}
        end
        def self.write(path, *args); nil; end
      end
    RB
    combined = Chiburu::RackEntry.combine(source.delete_suffix(app), app)
    out, err, status = Open3.capture3(ENV.fetch('MRUBY', 'mruby'), '-e', combined + "\np $events")
    assert status.success?, err
    assert_equal "[:constructed, :request]\n", out
    assert_equal 'explicit_run', Chiburu::RackEntry.analyze(app)[:kind]
    refute Chiburu::RackEntry.analyze(app)[:snapshot_safe]
  end

  def test_legacy_global_and_unrelated_names
    source = "$APP = App.new\n# Chiburu.run(fake)\nOther.run(x)\n"
    result = Chiburu::RackEntry.combine('', source)
    assert result.end_with?("Chiburu.run($APP)\n")
    explicit = Chiburu::RackEntry.combine('', "$APP = App.new\nChiburu.run($APP)\n")
    assert_equal 1, explicit.scan('Chiburu.run($APP)').size
  end

  def test_ambiguous_boundaries_are_rejected
    ["if ready; Chiburu.run(app); end", "Chiburu.run(app); puts :after",
     "Chiburu.run(a); Chiburu.run(b)", "def setup; Chiburu.run(app); end",
     "Chiburu.run(*apps)", "Chiburu.run(app) {}", "Chiburu.run(app: app)",
     "Chiburu.run(app, other)", "Chiburu&.run(app)"].each do |source|
      assert_raises(ArgumentError, source) { Chiburu::RackEntry.analyze(source) }
    end
  end
end
