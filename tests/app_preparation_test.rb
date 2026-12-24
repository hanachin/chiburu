# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative '../compiler/ruby/chiburu/lib/source_loader_plan'

class AppPreparationTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  BLOG = File.join(ROOT, 'examples/sinatra-blog')

  def setup
    @dir = Dir.mktmpdir('chiburu-prepare-')
    @app = File.join(@dir, 'site')
    @build = File.join(@app, 'build')
    FileUtils.mkdir_p(File.join(@app, 'views'))
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def write(name, text)
    path = File.expand_path(name, @app)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def prepare(entry, task: 'app:prepare', gemfile: nil)
    capture = {}
    capture[:gemfile] = gemfile if gemfile
    env = {'APP' => File.join(@app, entry), 'BUILD_DIR' => @build, 'PREPARED' => nil,
           'MRBC' => nil, 'WAT2WASM' => nil, 'NODE' => nil,
           'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: capture)}
    output, status = Open3.capture2e(env, 'rake', task, chdir: ROOT)
    assert status.success?, output
    filename = task == 'app:prepare' ? 'manifest' : task.split(':').last
    JSON.parse(File.read(File.join(@build, 'app-prepare', "#{filename}.json")))
  end

  def test_rack_only_for_the_selected_entry
    plain = write('app.rb', "Chiburu.run(App.new)\n")
    write('config.ru', "\uFEFF# frozen_string_literal: true\nrun App.new\n__END__\ninvalid (\n")
    state = prepare('app.rb')
    assert_empty state.fetch('stages')
    assert_empty state.fetch('sources')
    assert_equal plain, state.fetch('entry_source')
    state = prepare('config.ru')
    assert_equal ['rack_builder'], state.fetch('stages')
    assert_equal 'config.ru', state.fetch('entry')
    code = File.read(state.fetch('entry_source'))
    assert_equal 1, code.scan('::Chiburu.run(::Rack::Builder.new').size
    refute_includes code, 'invalid ('
    assert_includes code, 'run App.new'
  end

  def test_ruby_methods_are_left_to_the_application
    app = write('app.rb', "class App\n def page; erb :page; end\nend")
    view = write('views/page.erb', 'rendered')
    state = prepare('app.rb', gemfile: File.join(BLOG, 'Gemfile'))
    assert_empty state.fetch('stages')
    assert_empty state.fetch('sources')
    refute_includes state.fetch('dependencies'), view
    assert_equal app, state.fetch('entry_source')
    assert_includes File.read(app), 'erb :page'
  end

  def test_rack_wrapper_tracks_only_the_rackup_source
    original = write('config.ru', "class App\n def page; erb :page; end\nend\nrun App.new\n")
    write('views/page.erb', 'first')
    state = prepare('config.ru', task: 'app:prepare:rack_builder')
    assert_equal state, prepare('config.ru')
    assert_equal ['config.ru'], state.fetch('sources').keys
    output = state.fetch('entry_source')
    assert_includes File.read(output), 'erb :page'
    before = File.mtime(output)
    write('views/page.erb', 'second')
    prepare('config.ru')
    assert_equal before, File.mtime(output)
    File.write(original, "run Other.new\n")
    prepare('config.ru')
    assert_includes File.read(output), 'run Other.new'
  end

  def test_rack_require_relative_uses_the_original_directory
    entry = write('config.ru', "require_relative '../shared/helper'\nrun App.new\n")
    helper = write('../shared/helper.rb', "class App; end")
    state = prepare('config.ru')
    overrides = {entry => state.fetch('entry_source')}
    plan = ChiburuPrototype::SourceLoaderPlan.new(entry, prepared_sources: overrides).build
    assert_equal [entry, helper].sort, plan.fetch('files').map { |item| item.fetch('path') }.sort
    assert_equal helper, plan.fetch('callsites').first.fetch('resolved_path')
  end

  def test_optional_escape_accelerators_are_local_to_their_standard_library_wrappers
    entry = write('app.rb', "require 'erb'\nrequire 'erb/escape'\nrequire 'cgi/escape.so'\n")
    calls = ChiburuPrototype::SourceLoaderPlan.new(entry).build.fetch('callsites')
    %w[erb/escape cgi/escape.so].each do |feature|
      sites = calls.select { |site| site['feature'] == feature }
      direct = sites.find { |site| site['source_path'] == entry }
      refute_equal 'ruby_fallback', direct.fetch('resolution')
      next unless direct['resolution'] == 'native'

      wrapper = sites.find { |site| site['source_path'] != entry }
      assert_equal 'ruby_fallback', wrapper.fetch('resolution')
    end

    # A project can supply its own implementation under the same feature.
    local = write('erb/escape.rb', "module ERB::Escape; end\n")
    plan = ChiburuPrototype::SourceLoaderPlan.new(entry, load_path: [@app]).build
    shadowed = plan.fetch('callsites').select { |site| site['feature'] == 'erb/escape' }
    assert_equal [local], shadowed.map { |site| site['resolved_path'] }.uniq
  end
end
