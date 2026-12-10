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

  def prepare(entry, views: {}, task: 'app:prepare', success: true, gemfile: nil, routes: nil)
    capture = {erb_views: views}
    capture[:gemfile] = gemfile if gemfile
    capture[:sinatra_routes] = routes if routes
    env = {'APP' => File.join(@app, entry), 'BUILD_DIR' => @build, 'PREPARED' => nil,
           'MRBC' => nil, 'WAT2WASM' => nil, 'NODE' => nil,
           'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: capture)}
    output, status = Open3.capture2e(env, RbConfig.ruby, '-rrake', '-e', 'Rake.application.run', '--', task, chdir: ROOT)
    assert_equal success, status.success?, output
    return output unless success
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

  def test_sinatra_selection_follows_the_bundle_and_only_changes_opted_in_sources
    app = write('app.rb', "class App\n def page; erb :page; end\nend")
    write('other.rb', "class Other\n def page; erb :custom; end\nend")
    write('views/page.erb', 'rendered')
    write('Gemfile', "source 'https://rubygems.org'\n# gem 'sinatra'\n")
    views = {'app.rb' => 'views'}
    assert_equal ['erb'], prepare('app.rb', views: views).fetch('stages')
    bundle = File.join(@dir, 'locked')
    FileUtils.mkdir_p(bundle)
    FileUtils.cp([File.join(BLOG, 'Gemfile'), File.join(BLOG, 'Gemfile.lock')], bundle)
    gemfile = File.join(bundle, 'Gemfile')
    state = prepare('app.rb', gemfile: gemfile, task: 'app:prepare:sinatra')
    assert_equal ['sinatra'], state.fetch('stages')
    assert_empty state.fetch('sources')
    state = prepare('app.rb', views: views, gemfile: gemfile)
    assert_equal ['app.rb'], state.fetch('sources').keys
    assert_equal 'rendered', render(state.fetch('entry_source'))
    assert_includes File.read(app), 'erb :page'
  end

  def test_declared_routes_preserve_order_and_rebuild_on_edit
    write('config.ru', "require_relative 'routes'\nrun Site.new!\n")
    source = <<~RUBY
      class Site < SinatraEndpoints
        endpoint :get, "/posts/new", :form
        endpoint :get, "/posts/:slug", :detail
        endpoint :post, "/posts", :publish
      end
    RUBY
    write('routes.rb', source)
    build = -> { prepare('config.ru', routes: 'routes.rb') }
    manifest = build.call
    assert_equal %w[sinatra_routes rack_builder], manifest.fetch('stages')
    generated = manifest.fetch('sources').fetch('routes.rb')
    router = Module.new.module_eval(File.read(generated) + "\nSite.new!")
    %i[form detail publish unmatched].each { |name| router.define_singleton_method(name) { |_env| name } }
    call = ->(method, path) { router.call('REQUEST_METHOD' => method, 'PATH_INFO' => path) }
    assert_equal :form, call.call('HEAD', '/posts/new')
    assert_equal :detail, call.call('GET', '/posts/hello')
    assert_equal :publish, call.call('POST', '/posts')
    %w[/posts/ /posts/one/two /posts/%2F/extra].each { |path| assert_equal :unmatched, call.call('GET', path) }
    write('routes.rb', source.sub('/posts/new', '/write'))
    assert_includes File.read(build.call.fetch('sources').fetch('routes.rb')), '"/write"'
    write('routes.rb', source.sub(':form', ':form, condition: true'))
    assert_includes prepare('config.ru', routes: 'routes.rb', success: false), 'expected endpoint'
    write('routes.rb', source.sub('/posts/:slug', '/posts/*'))
    assert_includes prepare('config.ru', routes: 'routes.rb', success: false), 'unsupported endpoint path'
  end

  def test_rack_receives_the_preceding_stage_even_for_the_same_file
    source = "class App\n def page; erb :page; end\nend\nrun App.new\n"
    original = write('config.ru', source)
    write('views/page.erb', 'first')
    write('extra.rb', "class Extra\n def page; erb :page; end\nend")
    write('other/page.erb', 'second')
    FileUtils.cp([File.join(BLOG, 'Gemfile'), File.join(BLOG, 'Gemfile.lock')], @app)
    views = {'config.ru' => 'views', 'extra.rb' => 'other'}
    intermediate = prepare('config.ru', views: views, task: 'app:prepare:sinatra')
    refute_includes File.read(intermediate.fetch('entry_source')), 'Rack::Builder'
    final = prepare('config.ru', views: views, task: 'app:prepare:rack_builder')
    assert_equal %w[sinatra rack_builder], final.fetch('stages')
    assert_equal final, prepare('config.ru', views: views)
    code = File.read(final.fetch('entry_source'))
    assert_equal 1, code.scan('::Chiburu.run(::Rack::Builder.new').size
    assert_includes code, 'first'
    refute_includes code, 'erb :page'
    assert_includes File.read(final.fetch('sources').fetch('extra.rb')), 'second'
    assert_includes final.fetch('dependencies'), File.join(@app, 'other/page.erb')
    assert_equal source, File.read(original)
    rack_only = prepare('config.ru')
    assert_includes File.read(rack_only.fetch('entry_source')), 'erb :page'
    refute_includes File.read(prepare('config.ru', views: views).fetch('entry_source')), 'erb :page'
  end

  def test_template_edits_additions_and_removals
    write('app.rb', "class App\n def page; erb :page; end\nend")
    page = write('views/page.erb', 'first')
    state = -> { prepare('app.rb', views: {'app.rb' => 'views'}) }
    output = state.call.fetch('entry_source')
    assert_equal 'first', render(output)
    time = File.mtime(output)
    state.call
    assert_equal time, File.mtime(output)
    write('views/page.erb', 'second')
    state.call
    assert_equal 'second', render(output)
    layout = write('views/layout.erb', '[<%= yield %>]')
    assert_includes state.call.fetch('dependencies'), layout
    assert_equal '[second]', render(output)
    File.unlink(layout)
    refute_includes state.call.fetch('dependencies'), layout
    assert_equal 'second', render(output)
    File.unlink(page)
    assert_includes prepare('app.rb', views: {'app.rb' => 'views'}, success: false), 'missing template'
  end

  def test_require_relative_in_generated_ruby_uses_the_original_directory
    entry = write('app.rb', "class App\n def page; erb :page; end\nend")
    helper = write('../shared/helper.rb', "module Helper; end")
    write('views/page.erb', "<% require_relative '../shared/helper' %>")
    state = prepare('app.rb', views: {'app.rb' => 'views'})
    overrides = {entry => state.fetch('entry_source')}
    plan = ChiburuPrototype::SourceLoaderPlan.new(entry, prepared_sources: overrides).build
    assert_equal [entry, helper].sort, plan.fetch('files').map { |item| item.fetch('path') }.sort
    assert_equal helper, plan.fetch('callsites').first.fetch('resolved_path')
  end

  def render(path)
    Module.new.module_eval("#{File.read(path)}\nApp.new.page", path)
  end
end
