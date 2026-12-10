# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../compiler/ruby/capture/erb_views'

class ErbViewsTest < Minitest::Test
  def with_views(files, call)
    Dir.mktmpdir do |directory|
      files.each { |name, text| File.write(File.join(directory, "#{name}.erb"), text) }
      path = File.join(directory, 'app.rb')
      source = "class Site\n def page(value)\n #{call}\n end\nend"
      compiled = ChiburuPrototype::RubyIR::ErbViews.new(path, directory).expand(source)
      yield Module.new.module_eval("#{compiled}\nSite.new", path)
    end
  end

  def test_layout_runs_after_body_and_locals_are_evaluated_once
    files = {'layout' => '<% log << :layout %><%= yield %>|<%= yield %>',
             'page' => '<% log << :page %>日本語<%= text %><%# ignored %>'}
    with_views(files, 'erb :page, locals: {log: value, text: (value << :argument; 42)}') do |site|
      log = []
      assert_equal '日本語42|日本語42', site.page(log)
      assert_equal %i[argument page layout], log
    end
  end

  def test_partial_control_flow_and_named_layout
    files = {'layout' => 'default(<%= yield %>)', 'outer' => '[<%= yield %>]',
             'list' => '<% items.each do |item| %><%= erb :item, locals: {item:} %><% end %>',
             'item' => '<% if item %><%= item %><% else %>-<% end %>'}
    with_views(files, 'erb :list, layout: :outer, locals: {items: value}') do |site|
      assert_equal '[沖縄-]', site.page(['沖縄', nil])
    end
  end

  def test_without_layout
    [ {}, {'layout' => 'unused'} ].each do |frames|
      args = frames.empty? ? '' : ', layout: false'
      with_views(frames.merge('item' => 'ok'), "erb :item#{args}") { |site| assert_equal 'ok', site.page(nil) }
    end
  end

  def test_invalid_calls_are_reported_at_build_time
    {'erb value' => 'literal', 'erb :missing' => 'missing.erb',
     'erb :item, locals: value' => 'literal hash',
     'erb :item, escape_html: true' => 'supported options',
     'erb :item, layout: :missing' => 'missing.erb'}.each do |call, expected|
      error = assert_raises(ArgumentError) { with_views({'item' => 'ok'}, call) { flunk } }
      assert_includes error.message, expected
    end
  end
end
