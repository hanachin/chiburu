# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/rack_entry'
class FocusEntryTest < Minitest::Test
  def test_no_argument_marker_allows_non_rack_program
    source="x = 7\nChiburu.focus\nputs x + 1\n"
    assert_equal 'explicit_focus',Chiburu::FocusEntry.analyze(source)[:kind]
    refute_includes Chiburu::RackEntry.combine('',source),'Chiburu.run'
    api=Prism.parse_file(File.expand_path('../runtime/rack.rb',__dir__)).value.statements.body.last
    focus=api.body.body.find{|node|node.is_a?(Prism::DefNode)&&node.name==:focus}.location.slice
    out,err,status=Open3.capture3(ENV.fetch('MRUBY','mruby'),'-e',"module Chiburu\n#{focus}\nend\nx=7\np Chiburu.focus\nputs x+1")
    assert status.success?,err
    assert_equal "nil\n8\n",out
  end
  def test_invalid_marker_shapes
    ['Chiburu.focus(1)','Chiburu.focus {}','if true; Chiburu.focus; end','Chiburu.focus; Chiburu.focus','def f; Chiburu.focus; end','Chiburu&.focus'].each do |src|
      assert_raises(ArgumentError){Chiburu::FocusEntry.analyze(src)}
    end
    assert_equal 'none',Chiburu::FocusEntry.analyze('Chiburu.run(app)')[:kind]
  end
end
