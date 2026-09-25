# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../lib/chiburu/method_aliases'

class MethodAliasesTest < Minitest::Test
  def test_aliases_are_owner_scoped
    assert_equal 'key?', Chiburu::MethodAliases.canonical(:hash, 'include?')
    assert_equal 'include?', Chiburu::MethodAliases.canonical(:array, 'include?')
    assert_equal 'include?', Chiburu::MethodAliases.canonical(:string, 'include?')
  end

  def test_mruby_aliases_have_one_canonical_name
    assert_equal 'push', Chiburu::MethodAliases.canonical(:array, 'append')
    assert_equal 'unshift', Chiburu::MethodAliases.canonical(:array, 'prepend')
    assert_equal 'merge!', Chiburu::MethodAliases.canonical(:hash, 'update')
    assert_equal 'succ', Chiburu::MethodAliases.canonical(:string, 'next')
    assert_equal 'succ!', Chiburu::MethodAliases.canonical(:string, 'next!')
  end

  def test_equivalent_names_include_canonical_and_aliases
    assert_equal %w[key? has_key? include? member?].sort,
      Chiburu::MethodAliases.equivalent_names(:hash, 'has_key?').sort
  end

  def test_generated_rust_uses_same_hashes
    rust = Chiburu::MethodAliases.render_rust
    assert_includes rust, "#{Chiburu::MethodAliases.fnv1a('next')}=>#{Chiburu::MethodAliases.fnv1a('succ')}"
    assert_includes rust, 'canonical_array_method'
    assert_includes rust, 'canonical_hash_method'
    assert_includes rust, 'canonical_string_method'
  end

  def test_generated_rust_file_is_current
    path = File.expand_path('../runtime/src/method_aliases.rs', __dir__)
    assert_equal Chiburu::MethodAliases.render_rust, File.read(path)
  end
end
