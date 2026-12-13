# frozen_string_literal: true
require 'json'
require 'open3'
require 'tmpdir'

# Each build gets its own Rake inventory. The compiler core and mrbc unit
# cache are warm during sampling. Force only the application capture task.
module NativeReleaseCheck
  ROOT = File.expand_path('..', __dir__)
  EXAMPLES = %w[hello articles-api sinatra-blog].freeze

  def self.options(name)
    case name
    when 'hello' then {'capture'=>{}}
    when 'articles-api'
      JSON.parse(File.read(File.join(ROOT,'examples',name,'build-options.json')))
    when 'sinatra-blog'
      required = %w[REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_PORT HTTP_HOST]
      {'capture'=>{'gemfile'=>'examples/sinatra-blog/Gemfile','preload_constants'=>['Rack::Multipart'],
                   'erb_views'=>{'app.rb'=>'views'},'environment'=>{'APP_ENV'=>'production','RACK_ENV'=>'production'}},
       'required_request_fields'=>required, 'request_field_names'=>required + %w[CONTENT_TYPE CONTENT_LENGTH CHIBURU_URL_SCHEME],
       'request_fields_utf8'=>true}
    else raise ArgumentError, name
    end
  end

  def self.environment(name, directory)
    config = options(name)
    env = {'RUBY_BOX'=>'1', 'APP'=>File.join(ROOT,'examples',name,name=='hello' ? 'app.rb' : 'config.ru'),
           'BUILD_DIR'=>directory, 'PREPARED'=>nil, 'CHIBURU_BUILD_OPTIONS'=>JSON.generate(config)}
    env['CHIBURU_URI_HOST']='1' unless name=='hello'
    env['CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS']='0' if name=='sinatra-blog'
    env
  end

  def self.verify(name, env)
    system(env, 'rake','static:release', chdir: ROOT, exception: true)
    check_release(name,env)
  end

  def self.check_release(name, env)
    static = File.join(env.fetch('BUILD_DIR'),'static')
    manifest = JSON.parse(File.read(File.join(static,'compiled','manifest.json')))
    unless manifest.fetch('execution_backend') == 'static-aot' && manifest.fetch('runtime_dynamic_imports').zero?
      raise "expected a standalone static release for #{name}"
    end
    release = File.join(static,'release')
    node = ENV.fetch('NODE','node')
    if name == 'hello'
      script = <<~JS
        import { readFile } from 'node:fs/promises'
        import { instantiate } from './app.mjs'
        import assert from 'node:assert/strict'
        const app = await instantiate(await readFile('./app.wasm'))
        const reply = await app.call({REQUEST_METHOD:'GET', PATH_INFO:'/'})
        assert.equal(reply.status, 200)
        assert.equal(new TextDecoder().decode(reply.body), 'Hello, Chiburu!\\n')
      JS
      system(node,'--input-type=module','-e',script,chdir: release,exception: true)
    else
      checker = name=='articles-api' ? 'examples/articles-api/check.mjs' : 'validation/check_sinatra_blog.mjs'
      system(node,checker,release,chdir: ROOT,exception: true)
    end
  end

  def self.sample(env)
    script = <<~'SCRIPT'
      Rake::Task.define_task('sample_capture') do
        target = Rake::Task[File.join(ENV.fetch('BUILD_DIR'),'application.json')]
        target.prerequisite_tasks.each(&:invoke)
        require File.expand_path('compiler/ruby/capture/project_capture')
        # Time the actual file load separately from capture. A new process
        # installs these probes after the core task, only for this sample.
        elapsed = []
        timer = ->(&work) do
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result = work.call
          elapsed << Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
          result
        end
        Ruby::Box.prepend(Module.new do
          define_method(:load) do |path|
            File.basename(path)=='units.rb' ? timer.call { super(path) } : super(path)
          end
        end)
        target.execute
        raise "unexpected load count #{elapsed.length}" unless elapsed.length == 1
        puts JSON.generate(build_stage: 'file_load', seconds: elapsed.sum)
      end
    SCRIPT
    output, status = Open3.capture2e(env,'rake','-E',script,'sample_capture',chdir: ROOT)
    raise output unless status.success?
    rows = output.lines.filter_map { |line| JSON.parse(line) if line.start_with?('{"build_stage"') }
    raise 'expected a warm RITE cache' if rows.any? { |row| %w[core source_unit].include?(row['build_stage']) }
    stages = rows.to_h { |row| [row.fetch('build_stage'),row.fetch('seconds')] }
    %w[file_load capture].to_h { |stage| [stage,stages.fetch(stage)] }
  end

  def self.run(names, repeats)
    raise ArgumentError, 'samples must be positive and odd' unless repeats.positive? && repeats.odd?
    Dir.mktmpdir('native-release-check') do |dir|
      cases = names.to_h { |name| [name,environment(name,File.join(dir,name))] }
      # Never time a partial migration or an unverified release.
      cases.each { |name,env| verify(name,env) }
      cases.each do |name,env|
        times = Array.new(repeats) { sample(env) }
        %w[file_load capture].each do |stage|
          values = times.map { |row| row.fetch(stage) }
          puts JSON.generate(example: name, stage: stage, seconds: values, median: values.sort[repeats/2])
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  NativeReleaseCheck.run(NativeReleaseCheck::EXAMPLES, Integer(ENV.fetch('SAMPLES','3')))
end
