# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../compiler/ruby/host/compiler_entry'

class FileBodiesTest < Minitest::Test
  def capture(source, dependency = nil)
    Dir.mktmpdir do |directory|
      path = File.join(directory, 'entry.rb')
      File.write(path, source)
      File.write(File.join(directory, 'feature.rb'), dependency) if dependency
      ChiburuWIT.capture_native_rack(path).fetch(:app)
    end
  end

  def test_failed_require_is_retried_once
    feature = <<~'RUBY'
      $attempts = ($attempts || 0) + 1
      raise 'retry' if $attempts == 1
    RUBY
    result = capture(<<~'RUBY', feature)
      begin
        require_relative 'feature'
      rescue RuntimeError
        retried = require_relative 'feature'
      end
      Chiburu.run([retried, require_relative('feature'), $attempts])
    RUBY
    assert_equal [true, false, 2], result
  end

  def test_module_body_and_shared_block_registers
    result = capture(<<~'RUBY')
      module Values
        values = []
        n = 0
        100.times { n += 1; values << n }
        DATA = values
      end
      Chiburu.run(Values::DATA)
    RUBY
    assert_equal (1..100).to_a, result
  end

  def test_late_parent_method
    result = capture(<<~'RUBY')
      class Parent; end
      class Child < Parent; end
      child = Child.new
      class Parent
        def hi; 42; end
      end
      Chiburu.run(child.hi)
    RUBY
    assert_equal 42, result
  end

  def test_unwind_preserves_ensure
    result = capture(<<~'RUBY')
      state = []
      begin
        raise 'failed'
      rescue RuntimeError
        state << :rescued
      ensure
        state << :ensured
      end
      Chiburu.run(state)
    RUBY
    assert_equal [:rescued, :ensured], result
  end
end
