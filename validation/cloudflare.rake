# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require_relative 'rack_release'
require_relative 'static_rack_checks'
require_relative 'native_release'

namespace :check do
  desc 'Check application-defined Host services, binding isolation and composition with D1'
  task host_services: :compiler do
    sh RbConfig.ruby, File.join(__dir__, 'host-services/check.rb')
  end

  desc 'Build and verify the Cloudflare D1 and Access Rack samples'
  task cloudflare: :compiler do
    node = ENV.fetch('NODE', 'node')

    Dir.mktmpdir('chiburu-cloudflare-') do |directory|
      columns = File.join(__dir__, 'd1-columns')
      sh node, File.join(columns, 'schema.mjs')
      settings = JSON.generate(d1_migrations: {DB: File.join(columns, 'migrations')})
      release = RackRelease.build(File.join(columns, 'app.rb'), File.join(directory, 'columns'),
                                  environment: {'CHIBURU_BUILD_OPTIONS' => settings})
      sh node, File.join(columns, 'check.mjs'), release
      %w[mutable retag].each do |name|
        example = RackRelease.build(File.join(columns, "#{name}.rb"), File.join(directory, name),
                                    environment: {'CHIBURU_BUILD_OPTIONS' => settings, 'WASM_OPT' => ''})
        sh node, File.join(columns, 'check.mjs'), example, "--#{name}"
      end
      %w[d1 access].each do |service|
        source = File.join(__dir__, "cloudflare_#{service}_app.rb")
        release = RackRelease.build(source, File.join(directory, service))
        checker = File.join(__dir__, "check_cloudflare_#{service}.mjs")
        sh node, checker, release
        next unless service == 'd1'

        # Exercise the byte-only D1 binding as well as the default text runtime.
        isolated = RackRelease.build(source, File.join(directory, 'd1-only'),
                                     environment: {'CHIBURU_JS_STRINGS'=>'0'})
        sh node, checker, isolated, '--d1-only'
      end
    end
  end

  desc 'Run unmodified Rack query and form parsing on the reference Wasm VM'
  task :rack_params_vm do
    root = RackRelease::ROOT
    build = File.expand_path(File.join(ENV.fetch('BUILD_DIR', 'build'), 'rack-params'), root)
    entry = File.join(__dir__, 'rack-params/app.rb')
    gemfile = File.join(root, 'examples/sinatra-blog/Gemfile')
    capture = {gemfile: gemfile, preload_constants: %w[Rack::Multipart Rack::MediaType]}
    rake = [RbConfig.ruby, '-rrake', '-e', 'Rake.application.run', '--']
    prepared = File.join(build, 'prepared.json')
    sh({'APP' => entry, 'BUILD_DIR' => build, 'PREPARED' => nil,
        'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: capture)}, *rake, prepared)
    sh({'APP' => nil, 'BUILD_DIR' => build, 'PREPARED' => prepared,
        'CHIBURU_CORE' => File.join(build, 'core.json')}, *rake, 'static:reference')
    sh ENV.fetch('NODE', 'node'), File.join(__dir__, 'rack-params/check.mjs'), File.join(build, 'static/reference')
  end

  desc 'Build and verify Rack query and form parsing as static Wasm'
  task rack_params: :compiler do
    entry = File.join(__dir__, 'rack-params/static_app.rb')
    gemfile = File.join(RackRelease::ROOT, 'examples/sinatra-blog/Gemfile')
    capture = {gemfile: gemfile, preload_constants: %w[Rack::Multipart Rack::MediaType]}
    fields = JSON.parse(File.read(File.join(File.dirname(gemfile), 'worker-fields.json')))
    Dir.mktmpdir('chiburu-rack-params-') do |build|
      release = RackRelease.build(entry, build, environment: {'CHIBURU_STATIC_DIAGNOSTICS' => '1', 'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: capture, optional_request_fields: fields)})
      sh ENV.fetch('NODE', 'node'), File.join(__dir__, 'rack-params/check.mjs'), release, '--errors'
    end
  end

  desc 'Check the query Host against Rack and run Ruby consumers of the decoded pairs'
  task query_host: :compiler do
    fixture = File.join(__dir__, 'query-host')
    gemfile = File.join(RackRelease::ROOT, 'examples/sinatra-blog/Gemfile')
    capture = {gemfile: gemfile, preload_constants: %w[Rack::Multipart Rack::Request Rack::MediaType]}
    node = ENV.fetch('NODE', 'node')
    sh({'BUNDLE_GEMFILE' => gemfile}, node, File.join(fixture, 'compare.mjs'))
    Dir.mktmpdir('chiburu-query-') do |build|
      get, blocks = %w[app blocks].map do |name|
        RackRelease.build(File.join(fixture, "#{name}.rb"), File.join(build, name), environment: {
          'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: capture), 'CHIBURU_URI_HOST' => '1'
        })
      end
      sh({'BUNDLE_GEMFILE' => gemfile}, node, File.join(fixture, 'check.mjs'), get, '--blocks', blocks)
    end
  end

  desc 'Check Rack form parsing and deferred request body transfers'
  task multipart_host: :compiler do
    root = RackRelease::ROOT
    gemfile = File.join(root, 'examples/sinatra-blog/Gemfile')
    capture = {gemfile: gemfile, preload_constants: %w[Rack::Multipart Rack::Request Rack::MediaType]}
    fixture = File.join(__dir__, 'multipart-host')
    Dir.mktmpdir('chiburu-multipart-host-') do |build|
      env = {'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: capture), 'CHIBURU_URI_HOST' => '1'}
      releases = %w[app state].map do |name|
        RackRelease.build(File.join(fixture, "#{name}.rb"), File.join(build, name), environment: env)
      end
      sh({'BUNDLE_GEMFILE' => gemfile}, ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), *releases)
      sh ENV.fetch('NODE', 'node'), File.join(fixture, 'worker.mjs'), releases.first
    end
  end

  desc 'Check WasmGC request isolation during reentry and concurrent Worker fetches'
  task request_gc: :compiler do
    node = ENV.fetch('NODE', 'node')
    Dir.mktmpdir('chiburu-request-gc-') do |dir|
      {'hello' => %w[state], 'articles-api' => %w[check workerd], 'sinatra-blog' => %w[identity]}.each do |name, tests|
        build = File.join(dir, name)
        env = NativeReleaseCheck.environment(name, build).merge('CHIBURU_REQUEST_GC' => nil, 'CHIBURU_JS_STRINGS' => nil)
        NativeReleaseCheck.verify(name, env)
        tests.each do |test|
          sh node, File.join(__dir__, 'request-gc', "#{test}.mjs"), File.join(build, 'static', 'release')
        end
      end
    end
  end

  desc 'Capture the Sinatra examples in Ruby::Box and verify their static Wasm releases'
  task box_sinatra: :compiler do
    %w[articles-api sinatra-blog].each do |name|
      directory = File.join(RackRelease::ROOT, 'examples', name, 'build', 'box')
      NativeReleaseCheck.verify(name, NativeReleaseCheck.environment(name, directory))
    end
  end

  desc 'Compile and exercise the Sinatra applications with an open request environment'
  task sinatra_open_headers: :compiler do
    %w[articles-api sinatra-blog].each do |name|
      Dir.mktmpdir(name) do |dir|
        env = NativeReleaseCheck.environment(name, dir)
        options = JSON.parse(env.fetch('CHIBURU_BUILD_OPTIONS'))
        options.delete('request_field_names')
        env['CHIBURU_BUILD_OPTIONS'] = JSON.generate(options)
        NativeReleaseCheck.verify(name, env)
        if name == 'articles-api'
          sh ENV.fetch('NODE', 'node'), File.join(__dir__, 'check_open_headers.mjs'), File.join(dir, 'static/release')
        end
      end
    end
  end

  desc 'Build the Sinatra blog and exercise its Worker, form and D1 routes'
  task sinatra_blog: :compiler do
    blog = File.join(RackRelease::ROOT, 'examples', 'sinatra-blog')
    gemfile = File.join(blog, 'Gemfile')
    options = NativeReleaseCheck.options('sinatra-blog')
    options.fetch('capture')['gemfile'] = gemfile
    sh({'BUNDLE_GEMFILE' => gemfile}, 'bundle', 'exec', RbConfig.ruby,
       File.join(__dir__, 'check_sinatra_blog_access.rb'))
    release = RackRelease.build(File.join(blog, 'config.ru'), File.join(blog, 'build'),
                                environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(options), 'CHIBURU_URI_HOST' => '1'})
    sh ENV.fetch('NODE', 'node'), File.join(__dir__, 'check_sinatra_blog.mjs'), release
  end

  desc 'Run the built Sinatra Worker and local D1 in workerd'
  task :sinatra_blog_workerd do
    blog = File.join(RackRelease::ROOT, 'examples', 'sinatra-blog')
    Dir.chdir(blog) do
      sh 'pnpm', 'exec', 'cf', 'build', '--mode', 'local-access'
      sh ENV.fetch('NODE', 'node'), File.join(__dir__, 'check_sinatra_blog.mjs'),
         'build/static/release', '--workerd', '.cloudflare/output/v1/workers/default'
    end
  end

  desc 'Compare Rack environment lookups, cookies and cookie sessions with CRuby'
  task rack_sessions: :compiler do
    fixture = File.join(__dir__, 'rack-session')
    cases = [{'PATH_INFO' => '/'}, {'PATH_INFO' => '/', 'HTTP_COOKIE' => 'theme=light'}]
    StaticRackChecks.compare('byte-edit', [['/abc', ''], ['/abc', 'a'], ['/abc', 'a123']],
                             oracle: :cruby, release_adapter: true, source: File.join(fixture, 'bytes.rb'))
    StaticRackChecks.compare('binary-record', [['/', ''], ['/a', 'x'], ['/ab', 'abc'], ['/xyz', 'あいう'],
                                               ['/abcde', 'あい'], ['/1234', 'abcd']],
                             oracle: :cruby, release_adapter: true, source: File.join(fixture, 'binary.rb'))
    StaticRackChecks.compare('environment-fetch', cases, oracle: :cruby, release_adapter: true,
                             source: File.join(fixture, 'environment.rb'))
    guards = ['', 'bad', 'missing', 'allow', 'test', '/'].map { |value| ['/', value] }
    StaticRackChecks.compare('request-guards', guards, oracle: :cruby, release_adapter: true,
                             source: File.join(fixture, 'guards.rb'))
    gemfile = File.expand_path('../examples/sinatra-blog/Gemfile', __dir__)
    fields = %w[CHIBURU_URL_SCHEME HTTP_COOKIE CONTENT_TYPE CONTENT_LENGTH]
    required = %w[REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_PORT HTTP_HOST]
    options = JSON.generate(capture: {gemfile: gemfile, environment: {'SESSION_SCOPE' => 'example'}}, request_fields_utf8: true,
                            required_request_fields: required, request_field_names: required + fields)
    Dir.mktmpdir('chiburu-encryptor-') do |directory|
      release = RackRelease.build(File.join(fixture, 'encryptor.ru'), directory,
                                  environment: {'CHIBURU_BUILD_OPTIONS' => options})
      sh({'BUNDLE_GEMFILE' => gemfile, 'RUBY_BOX' => nil}, 'bundle', 'exec', RbConfig.ruby,
         File.join(fixture, 'interop.rb'), release)
    end
    Dir.mktmpdir('chiburu-session-') do |directory|
      release = RackRelease.build(File.join(fixture, 'plain.ru'), directory,
                                  environment: {'CHIBURU_BUILD_OPTIONS' => options, 'CHIBURU_URI_HOST' => '1'})
      sh ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), release
    end
    RackRelease.compare_sinatra('rack-cookies', fields)
    RackRelease.compare_sinatra('rack-session', fields)
    RackRelease.compare_sinatra('rack-remote-token', fields + %w[HTTP_X_CSRF_TOKEN HTTP_SEC_FETCH_SITE])
  end

  desc 'Compare Sinatra Classic production responses and access logs with CRuby'
  task sinatra_classic: :compiler do
    RackRelease.compare_sinatra('sinatra-classic', %w[CONTENT_TYPE CONTENT_LENGTH CHIBURU_URL_SCHEME])
  end

  desc 'Compare a Sinatra regexp before filter on CRuby and Wasm'
  task sinatra_regexp_filter: :compiler do
    RackRelease.compare_sinatra('sinatra-regexp-filter', %w[CHIBURU_ACCESS_EMAIL CHIBURU_URL_SCHEME])
  end

  desc 'Compare side effects, exceptions and collection snapshots on polymorphic values with CRuby'
  task polymorphic_values: :compiler do
    cases = [nil, false, true, 1, ['a'], 'surname', 'xyz', {'name' => ['a']}].map do |input|
      ['/', JSON.generate(input)]
    end
    cases << ['/display', '{"name":[true,null,false,-321,"b"]}']
    cases << ['/snapshot', '{"name":"old"}']
    StaticRackChecks.compare('polymorphic-values', cases, oracle: :cruby, release_adapter: true,
                             source: File.join(__dir__, 'polymorphic-dispatch/operations.rb'))
  end

  desc 'Compare polymorphic form and JSON operations including method override with CRuby'
  task polymorphic_dispatch: :polymorphic_values do
    RackRelease.compare_sinatra('polymorphic-dispatch', %w[CONTENT_TYPE CONTENT_LENGTH CHIBURU_URL_SCHEME HTTP_X_HTTP_METHOD_OVERRIDE])
  end
end

namespace :check do
  desc 'Exercise Rack request headers and repeated response fields in a static release'
  task rack_http: :compiler do
    Dir.mktmpdir('chiburu-rack-http') do |dir|
      fixture = File.join(__dir__, 'rack-http')
      names = %w[PATH_INFO REQUEST_METHOD HTTP_IF_NONE_MATCH HTTP_ACCEPT_LANGUAGE HTTP_X_VALUES]
      release = RackRelease.build(File.join(fixture, 'app.rb'), File.join(dir, 'headers'),
                                  environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(request_field_names: names)})
      node = ENV.fetch('NODE', 'node')
      sh node, File.join(fixture, 'check.mjs'), release
      if ENV['CHIBURU_REQUEST_GC'] != '0'
        sh node, File.join(fixture, 'input.mjs'), release
        bytes = RackRelease.build(File.join(fixture, 'app.rb'), File.join(dir, 'byte-headers'),
                                  environment: {'CHIBURU_JS_STRINGS' => '0',
                                                'CHIBURU_BUILD_OPTIONS' => JSON.generate(request_field_names: names)})
        sh node, File.join(fixture, 'input.mjs'), bytes
      end
      open_release = RackRelease.build(File.join(fixture, 'app.rb'), File.join(dir, 'open-headers'),
                                       environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: {})})
      sh node, File.join(fixture, 'check.mjs'), open_release, '--open'
      sh node, File.join(__dir__, 'check_request_wire.mjs'), File.join(open_release, 'app.wasm')
      computed = RackRelease.build(File.join(fixture, 'computed.rb'), File.join(dir, 'computed'),
                                   environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: {})})
      lazy = ENV['CHIBURU_REQUEST_GC'] != '0' && ENV['CHIBURU_JS_STRINGS'] != '0'
      sh node, File.join(fixture, 'computed.mjs'), computed, *(lazy ? ['--lazy'] : [])
      closed_names = %w[PATH_INFO QUERY_STRING HTTP_X_FOO HTTP_HOST CHIBURU_URL_SCHEME]
      closed = RackRelease.build(File.join(fixture, 'computed.rb'), File.join(dir, 'computed-closed'),
                                 environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(request_field_names: closed_names)})
      sh node, File.join(fixture, 'computed.mjs'), closed, '--closed'
      if ENV['CHIBURU_TEST_WORKERD'] == '1'
        sh node, File.join(fixture, 'workerd.mjs'), release
        sh node, File.join(fixture, 'workerd.mjs'), computed, '--computed'
        gemfile = File.join(RackRelease::ROOT, 'examples/sinatra-blog/Gemfile')
        options = {capture: {gemfile: gemfile}, request_field_names: %w[REQUEST_METHOD HTTP_IF_NONE_MATCH]}
        conditional = RackRelease.build(File.join(fixture, 'conditional_get.rb'), File.join(dir, 'conditional'),
                                        environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(options)})
        sh node, File.join(fixture, 'workerd.mjs'), conditional, '--conditional-get'
      end
    end
  end

  desc 'Exercise nested request delegates, environment writes and exception unwinding'
  task request_delegates: :compiler do
    sh RbConfig.ruby, File.join(__dir__, 'request-delegates', 'check.rb')
  end
end
