# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class CollectionTextSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  GROUP = Chiburu::Features::COLLECTION_TEXT_ENTRY_FEATURES.freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & GROUP

  def test_collection_text_entrypoints_are_independent
    {
      '[1].join(",")' => 'op_array_join',
      '[1].inspect' => 'op_array_text',
      '[1].to_s' => 'op_array_text',
      '({a: 1}).inspect' => 'op_hash_text',
      '({a: 1}).to_s' => 'op_hash_text'
    }.each do |source, expected|
      assert_equal [expected], selected(source), source
    end
  end

  def test_scalar_to_s_does_not_keep_collection_text
    assert_empty selected('1.to_s')
  end

  def test_strcat_uses_owner_specific_text_entry
    assert_equal ['op_array_text'], selected('"x#{[1]}"')
    assert_equal ['op_hash_text'], selected('"x#{{a: 1}}"')
  end
end
