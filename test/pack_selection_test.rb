# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class PackSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  GROUP = %w[op_array_pack op_string_unpack op_string_unpack1].freeze

  def selected(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime')) & GROUP
  end

  def test_pack_entrypoints_are_independent
    {
      '[1].pack("C")' => 'op_array_pack',
      '"\x01".unpack("C")' => 'op_string_unpack',
      '"\x01".unpack1("C")' => 'op_string_unpack1'
    }.each do |source, expected|
      assert_equal [expected], selected(source), source
    end
  end
end
