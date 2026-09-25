# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require_relative '../lib/chiburu/features'

class OpcodeSelectionTest < Minitest::Test
  RUNTIME = File.expand_path('../runtime', __dir__)

  def scan(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC','mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes)
  end

  def with_graph
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir,'core'))
      %w[iteration-enumerable-calls.json set-method-names.json enumerator-method-names.json].each do |name|
        FileUtils.cp(File.join(RUNTIME,'core',name),File.join(dir,'core',name))
      end
      path=File.join(dir,'core/iteration-enumerable-calls.json')
      yield dir,path,JSON.parse(File.read(path))
    end
  end

  def test_unused_internal_opcode_does_not_change_configuration
    scanner=scan('[1,2]')
    before=scanner.configuration(RUNTIME)
    assert_empty before.grep(/\Achiburu_core_/)
    refute_includes before,'op_super'
    with_graph do |dir,path,graph|
      graph.each { |entry| entry['opcodes'] |= ['SUPER'] }
      File.write(path,JSON.generate(graph))
      assert_equal before,scanner.configuration(dir)
    end
  end

  def test_selected_internal_opcode_is_retained
    scanner=scan('[1,2].collect { |value| value+1 }')
    before=scanner.configuration(RUNTIME)
    selected=before.grep(/\Achiburu_core_/)
    refute_empty selected
    refute_includes before,'op_super'
    with_graph do |dir,path,graph|
      index=Integer(selected.first.delete_prefix('chiburu_core_'))
      graph.fetch(index)['opcodes'] |= ['SUPER']
      File.write(path,JSON.generate(graph))
      after=scanner.configuration(dir)
      assert_includes after,'op_super'
      assert_equal selected,after.grep(/\Achiburu_core_/)
      assert_equal after,scanner.configuration(dir), 'selection must be repeatable'
    end
  end

  def test_selected_internal_operand_feature_is_retained
    flags=scan('{}.default').configuration(RUNTIME)
    assert_includes flags,'chiburu_core_36'
    assert_includes flags,'op_rest'
    assert_includes flags,'op_array'
  end

  def test_application_break_keeps_its_handler
    flags=scan("[1,2].each { |value| break value }").configuration(RUNTIME)
    assert_includes flags, "op_break"
  end

  def test_application_opcode_is_retained_without_internal_bodies
    flags=scan('class Parent; def value; 1; end; end; class Child < Parent; def value; super; end; end').configuration(RUNTIME)
    assert_includes flags,'op_super'
    assert_includes flags,'op_def'
  end
end
