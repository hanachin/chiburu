# frozen_string_literal: true
require 'rake'
require 'json'
require 'base64'
require 'digest'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tempfile'
require_relative 'source_units'
require_relative 'app_preparation'
require_relative '../chiburu/lib/mrbc'

module ChiburuBuild
  # Ordinary Rake file tasks own reuse, including final verification. No
  # cross-build Authority is accepted by the compiler. Files are local build
  # products: changing their contents manually requires rebuilding them.
  class Pipeline
    include Rake::DSL
    attr_reader :root, :directory, :entry, :paths
    def initialize(root:, environment:ENV)
      @root = File.expand_path(root)
      @environment = environment
      @entry = File.expand_path(environment.fetch('APP'), @root)
      raise ArgumentError, "application entry missing: #{@entry}" unless File.file?(@entry)
      @directory = File.expand_path(environment.fetch('BUILD_DIR', 'build/output'), @root)
      @options = JSON.parse(environment.fetch('CHIBURU_BUILD_OPTIONS', '{}'))
      raise ArgumentError, 'build options must be an object' unless @options.instance_of?(Hash) && (@options.keys-%w[capture flags host_services d1_migrations optional_request_fields request_field_names required_request_fields request_fields_utf8]).empty?
      @optional_fields = @options.fetch('optional_request_fields', {})
      unless @optional_fields.is_a?(Hash) && @optional_fields.all? { |key, text| key.match?(/\A[A-Z][A-Z0-9_]*\z/) && key != 'CHIBURU_URL_SCHEME' && text.is_a?(String) }
        raise ArgumentError, 'optional_request_fields must map CGI field names to strings'
      end
      @request_field_names = request_names('request_field_names')
      @required_request_fields = request_names('required_request_fields')
      @request_fields_utf8 = @options.fetch('request_fields_utf8', false)
      raise ArgumentError, 'request_fields_utf8 must be Boolean' unless [true, false].include?(@request_fields_utf8)
      if @request_field_names && ((@optional_fields.keys | Array(@required_request_fields)) - @request_field_names).any?
        raise ArgumentError, 'request_field_names must include optional and required request fields'
      end
      @capture_options = @options.fetch('capture', {})
      raise ArgumentError, 'invalid capture options' unless @capture_options.instance_of?(Hash) && (@capture_options.keys-%w[gemfile bootstrap_features load_path environment preload_constants]).empty?

      @capture_options['gemfile'] = File.expand_path(@capture_options['gemfile']) if @capture_options['gemfile']
      @flags = @options.fetch('flags', {})
      raise ArgumentError, 'compiler flags must be an object' unless @flags.instance_of?(Hash)
      static_settings=%w[CHIBURU_GRAPH_PARTITIONS CHIBURU_STATIC_VERBOSE CHIBURU_STATIC_LOG_INTERVAL CHIBURU_STATIC_DIAGNOSTICS CHIBURU_STATIC_PURE_SUMMARIES CHIBURU_STATIC_VALUE_JOINS CHIBURU_STATIC_BLOCK_JOINS CHIBURU_STATIC_HANDLER_JOINS CHIBURU_STATIC_NATIVE_REUSE CHIBURU_STATIC_MAX_NODES CHIBURU_STATIC_MAX_BRANCHES]
      @settings = environment.to_h.select { |key,_| key.start_with?('CHIBURU_') && !(%w[CHIBURU_BUILD_OPTIONS CHIBURU_BUILD_PROGRESS]+static_settings).include?(key) }
      @settings.merge!('RUBYOPT'=>environment['RUBYOPT'], 'LANG'=>environment['LANG'], 'LC_ALL'=>environment['LC_ALL'], 'TZ'=>environment['TZ'])
      @paths = %w[core capture prepared checked wat manifest wasm].to_h do |kind|
        [kind, File.join(directory, {'core'=>'core.json','capture'=>'application.json',
          'prepared'=>'prepared.json','checked'=>'checked-output.json','wat'=>'app.wat','manifest'=>'app.manifest.json','wasm'=>'app.wasm'}.fetch(kind))]
      end
    end

    attr_reader :edits
    def request_names(option)
      return unless @options.key?(option)
      names = @options.fetch(option)
      unless names.is_a?(Array) && names.size <= 128 && names.uniq.size == names.size &&
             names.all? { |name| name.is_a?(String) && name.match?(/\A[A-Z][A-Z0-9_]{0,127}\z/) }
        raise ArgumentError, "#{option} must contain unique CGI field names"
      end
      names.sort
    end
    private :request_names

    def self.write(path, bytes, only_if_changed:false)
      return false if only_if_changed && File.file?(path) && File.binread(path) == bytes
      FileUtils.mkdir_p(File.dirname(path))
      Tempfile.create(['.chiburu-', '.tmp'], File.dirname(path), binmode:true) do |file|
        file.write(bytes)
        file.flush
        file.fsync
        File.rename(file.path, path)
      end
      true
    end
    def json_write(path, value, only_if_changed:false)
      self.class.write(path, JSON.generate(value)+"\n", only_if_changed:only_if_changed)
    end
    def stamp(name, value)
      path = File.join(directory, 'dependencies', name+'.json')
      json_write(path, value, only_if_changed:true)
      path
    end
    # Probe tools only when their build step is requested. Rechecking an
    # unchanged identity preserves its timestamp and every downstream output.
    class ToolStamp < Rake::FileTask
      def needed? = true
    end

    def tool_stamp(name)
      path = File.join(directory, 'dependencies', name + '.json')
      ToolStamp.define_task(path) { json_write(path, yield, only_if_changed: true) }
      path
    end

    def tool_version(command)
      output, status = Open3.capture2e(command, '--version')
      raise ArgumentError, "cannot identify #{command}: #{output}" unless status.success? && !output.strip.empty?
      output.strip
    end
    def executable(command)
      candidates = command.include?(File::SEPARATOR) ? [File.expand_path(command,root)] :
        @environment.fetch('PATH','').split(File::PATH_SEPARATOR).map { |dir| File.join(dir,command) }
      candidates.find { |path| File.file?(path) && File.executable?(path) } || raise(ArgumentError,"executable missing: #{command}")
    end
    def ruby_identity
      {'engine'=>RUBY_ENGINE, 'version'=>RUBY_VERSION, 'patchlevel'=>RUBY_PATCHLEVEL,
       'platform'=>RUBY_PLATFORM, 'engine_version'=>(defined?(RUBY_ENGINE_VERSION) ? RUBY_ENGINE_VERSION : RUBY_VERSION),
       'gems'=>%w[prism rbs json].to_h { |name| spec=Gem::Specification.find_by_name(name); [name,spec.version.to_s] }}
    end
    def source_files
      Dir[File.expand_path('../../../{lib,runtime}/**/*', __dir__),
          File.join(root,'chiburu/{lib,compat,sig}/**/*'),
          File.join(root,'chiburu/source-loader/{demand_receiver*.rb,standard_core_rbs_normal_returns.rb,standard-core-rbs-normal-returns.json}'),
          File.join(root,'{capture,emission,host}/**/*')].select do |path|
        File.file?(path) && %w[.rb .rbs .json .wit .mjs .js .cjs].include?(File.extname(path)) &&
          !path.split('/').any? { |part| part.include?('results') || %w[fixtures tests node_modules].include?(part) } &&
          !path.end_with?('_test.rb', '-test.mjs')
      end.sort
    end
    def node_packages
      Dir[File.join(root,'host/node_modules/*/package.json')].sort.to_h do |path|
        value=JSON.parse(File.read(path))
        [path.delete_prefix(root+'/'),value.slice('name','version')]
      end
    end
    def core_sources(sources)
      sources.select { |path| path.start_with?(File.join(root,'chiburu/')) ||
        path.start_with?(File.join(root,'capture/')) ||
        (path.start_with?(File.join(root,'host/')) && %w[.rb .wit].include?(File.extname(path))) }
    end
    def app_dependencies(plan:nil)
      directories = [File.dirname(entry), *Array(@capture_options['load_path']),
        *Array(@capture_options['bootstrap_features']).map { |path| File.dirname(File.expand_path(path,root)) }]
      paths = directories.flat_map { |dir| Dir[File.join(File.expand_path(dir,root),'**/*.{rb,ru}')] }
      # Stage outputs are explicit prerequisites, never application inputs.
      paths.reject! { |path| path.start_with?(File.join(directory, 'app-prepare') + '/') }
      paths << entry
      plan ||= JSON.parse(File.read(@paths.fetch('capture'))).fetch('plan') if File.file?(@paths.fetch('capture'))
      paths.concat(Array(plan && plan['files']).filter_map { |row| row['path'] if File.file?(row['path'].to_s) })
      paths.concat(Array(plan && plan['file_inputs']))
      if (gemfile=@capture_options['gemfile'])
        paths.concat([File.expand_path(gemfile,root), File.expand_path(gemfile+'.lock',root)])
      end
      # External RBS inputs can affect analysis independently of source files.
      paths.concat(JSON.parse(@settings.fetch('CHIBURU_RBS_FILES','[]')))
      paths.map { |path| File.expand_path(path,root) }.select { |path| File.file?(path) }.uniq.sort
    end

    def install
      FileUtils.mkdir_p(directory)
      # Serialize independent rake processes sharing one output directory.
      @lock = File.open(File.join(directory,'.lock'), 'a')
      @lock.flock(File::LOCK_EX)
      at_exit { @lock.close unless @lock.closed? }
      gemfile = @capture_options['gemfile']
      adjacent = File.join(File.dirname(entry), 'Gemfile')
      gemfile ||= adjacent if File.file?(adjacent)
      @application = AppPreparation.new(self, gemfile: gemfile)
      @application.install
      if ENV['CHIBURU_EDIT_SESSION'] == '1'
        require_relative 'edit_session'
        @edits = EditSession.new(self)
      end
      sources = source_files
      capture_sources = sources.reject { |path| path.start_with?(File.join(root,'emission/')) }
      build_sources = [File.join(root,'Rakefile'),__FILE__,File.join(__dir__,'source_units.rb')]
      ruby = tool_stamp('ruby') { ruby_identity }
      mrbc = tool_stamp('mrbc') do
        @mrbc = executable(@environment.fetch('MRBC'))
        # Standalone mrbc reports the parser version, shared by distinct builds.
        {'version' => ChiburuPrototype::Mrbc.version(@mrbc), 'sha256' => Digest::SHA256.file(@mrbc).hexdigest}
      end
      assembler = tool_stamp('wat2wasm') do
        @wat2wasm = executable(@environment.fetch('WAT2WASM'))
        {'version' => tool_version(@wat2wasm)}
      end
      node = tool_stamp('node') do
        binary = executable(@environment.fetch('NODE', 'node'))
        lock = File.expand_path('../../pnpm-lock.yaml', root)
        {'version' => tool_version(binary), 'packages' => node_packages,
         'lock_sha256' => (Digest::SHA256.file(lock).hexdigest if File.file?(lock))}
      end
      core_config = stamp('core-settings',{'root'=>root,'environment'=>@settings})
      capture_config = stamp('capture-settings',{'root'=>root,'entry'=>entry,'capture'=>@capture_options,'environment'=>@settings})
      compiler_config = stamp('compiler-settings',{'flags'=>@flags,'environment'=>@settings})
      @core_inventory = stamp('core-sources',core_sources(sources))
      @compiler_inventory = stamp('compiler-sources',sources)
      @capture_inventory = stamp('capture-sources',capture_sources)
      @app_inventory = stamp('application-sources',app_dependencies)
      common = build_sources+[ruby,mrbc]
      unit_sources=sources.select { |path| path.start_with?(File.join(root,'chiburu/lib/')) && path.end_with?('.rb') }
      @source_units=SourceUnits.new(directory:File.join(directory,'units'),
        dependencies:common+[core_config,@core_inventory,File.join(root,'capture/project_capture.rb')]+unit_sources,
        writer:method(:json_write),measure:->(&work) { stage('source_unit',&work) })
      file paths.fetch('core') => common+[core_config,@core_inventory]+core_sources(sources) do
        stage('core') { produce_core }
      end
      refresh = @edits ? [stamp('editor', Process.clock_gettime(Process::CLOCK_MONOTONIC))] : []
      file paths.fetch('capture') => refresh+common+[@application.manifest,capture_config,node,paths.fetch('core'),@app_inventory,@capture_inventory]+capture_sources+app_dependencies do
        stage('capture') { capture }
      end
      # Standalone preparation and VM consumers still need inert RITE roots.
      # Static builds can link computed autoload targets on first use.
      @defer_import = @settings['CHIBURU_VM_EXPERIMENTS'] != '1' &&
        Rake.application.top_level_tasks.all? { |task| task == 'default' || task.start_with?('static:') }
      field_config = stamp('request-fields', [@optional_fields, @request_field_names, @required_request_fields, @request_fields_utf8, @defer_import])
      file paths.fetch('prepared') => common+[field_config,core_config,paths.fetch('core'),paths.fetch('capture'),@capture_inventory]+capture_sources+app_dependencies do
        stage('prepare_ir') { prepare }
      end
      file paths.fetch('checked') => common+[compiler_config,paths.fetch('core'),paths.fetch('prepared'),@compiler_inventory]+sources do
        stage('compile_and_verify') { compile }
      end
      file paths.fetch('wat') => [paths.fetch('checked')] do
        stage('wat') { self.class.write(paths.fetch('wat'), checked.fetch('wat')) }
      end
      file paths.fetch('manifest') => [paths.fetch('checked')] do
        stage('manifest') { json_write(paths.fetch('manifest'),checked.fetch('manifest')) }
      end
      file paths.fetch('wasm') => [paths.fetch('wat'),assembler] do
        stage('wasm') { assemble }
      end
      desc 'Build and verify the WIT Rack app (APP=..., BUILD_DIR=...)'
      task :build => [paths.fetch('wasm'),paths.fetch('manifest')]
      desc 'Prepare the reusable canonical core'
      task :core => paths.fetch('core')
      desc 'Prepare the application IR without generating Wasm'
      task :prepare => paths.fetch('prepared')
      task :default => :build
    end

    def stage(name)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      allocated = GC.stat(:total_allocated_objects)
      yield
      warn JSON.generate('build_stage'=>name,'seconds'=>Process.clock_gettime(Process::CLOCK_MONOTONIC)-started,
        'allocated_objects'=>GC.stat(:total_allocated_objects)-allocated)
    end
    def load_compiler
      require File.join(root,'capture/project_capture')
      require File.join(root,'host/compiler_entry')
    end
    def produce_core
      load_compiler
      payload = ChiburuPrototype::RubyIR::CoreBuildArtifact.produce(mrbc:@mrbc) { |store| @store = store }
      json_write(paths.fetch('core'),payload)
    end
    def store
      @store ||= ChiburuPrototype::RubyIR::CoreBuildArtifact::Store.new(JSON.parse(File.read(paths.fetch('core'))),mrbc:@mrbc)
    end
    def with_reference
      load_compiler
      previous = ENV['CHIBURU_RBS_FILES']
      defaults = %w[host.rbs application.rbs facades-analysis.rbs].map { |name| File.join(root,'host/generated',name) }
      ENV['CHIBURU_RBS_FILES'] = JSON.generate((JSON.parse(previous || '[]')+defaults).uniq)
      ChiburuPrototype::RubyIR::CoreBuildArtifact.within(store) { yield }
    ensure
      previous.nil? ? ENV.delete('CHIBURU_RBS_FILES') : ENV['CHIBURU_RBS_FILES']=previous
    end
    def capture_application(replay_loads: [])
      with_reference do
        options = @capture_options.transform_keys(&:to_sym)
        ChiburuWIT.capture_rack(entry, output: :draft, replay_loads: replay_loads, source_units: @source_units, prepared_sources: @application.prepared_sources, **options)
      end
    end
    def capture
      publish_capture(capture_application)
    end
    def publish_capture(image)
      @captured = image
      @stage_service = @registrations = nil
      # Refresh the dynamic file list before publishing its dependent output.
      json_write(@app_inventory, app_dependencies(plan:@captured.fetch('plan')),only_if_changed:true)
      json_write(paths.fetch('capture'),{'snapshot'=>@captured.fetch('program').snapshot,
        'rite'=>Base64.strict_encode64(@captured.fetch('rite')),'plan'=>@captured.fetch('plan'),'unit_cache'=>@source_units.summary})
    end
    # A cached snapshot has no live CRuby objects. Restore the same load
    # sequence once before resuming it or evaluating a source generator.
    def live_capture
      @live_capture ||= if @captured && @captured['session']
        @captured
      else
        loads = JSON.parse(File.read(paths.fetch('capture'))).fetch('plan').fetch('demand_loads', [])
        capture_application(replay_loads: loads)
      end
    end

    def registrations
      @registrations ||= begin
        snapshot = @prepared_snapshot || JSON.parse(File.read(paths.fetch('prepared'))).fetch('snapshot')
        snapshot.fetch('source_loader').fetch('autoloads')
      end
    end

    def load_registration(request)
      row = registrations.find do |registration|
        registration['resolution'] == 'ruby' && registration['path'] &&
          registration.slice('owner', 'name', 'feature') == request.except('require')
      end
      raise "no pending Ruby autoload for #{request.inspect}" unless row
      warn "Loading #{row['owner']}::#{row['name']} from #{row['feature']}"
      row.merge(request.slice('require'))
    end

    def resume_capture(request, discovery)
      if @edits
        @edits.checkpoints.request(request, discovery) { link_load(request, discovery) }
      else
        link_load(request, discovery)
      end
    end

    def link_load(request, discovery)
      row = load_registration(request)
      image = live_capture
      query, @suspended_generator = @suspended_generator, nil
      @live_capture = with_reference do
        image.fetch('session').resume(row) do
          next unless query
          following = @stage_service.evaluate(query) { |ids| @edits.observe(ids) }&.fetch('load_request', nil)
          load_registration(following) if following
        end
      end
      publish_capture(@live_capture)
      prepare
      return unless discovery
      require_relative '../capture/load_dependencies'
      ChiburuPrototype::RubyIR::LoadDependencies.new(image, @live_capture).transfer(discovery)
    end

    # File predicates can affect code generation even when the path is
    # missing. Keep the check inside the application, including ancestors
    # of a missing file. Never resolve paths relative to the build cwd.
    def file_predicate(operation, path)
      base = File.dirname(entry)
      return unless path.start_with?(base + '/') && path == File.expand_path(path)
      current = path
      until current == base
        return if File.symlink?(current)
        current = File.dirname(current)
      end
      case operation
      when 'exist?' then File.exist?(path)
      when 'file?' then File.file?(path)
      when 'directory?' then File.directory?(path)
      end
    end

    def stage_call(query)
      return evaluate(query) unless @edits
      @edits.checkpoints.query(query) { @edits.stage(query, evaluate(query)) }
    end

    def evaluate(query)
      if (operation = query['path_operation'])
        paths = query.fetch('arguments')
        path = case operation
        when 'exist?', 'file?', 'directory?'
          return {'value'=>file_predicate(operation, paths.fetch(0))}
        when 'dirname' then File.dirname(*paths)
        when 'join' then File.join(*paths)
        when 'expand_path'
          raise ArgumentError, 'environment-dependent path' if paths.first.start_with?('~') || !paths.last.start_with?('/')
          File.expand_path(*paths)
        else raise ArgumentError, 'unknown path operation'
        end
        return {'path'=>path}
      end
      @stage_service ||= begin
        require_relative '../capture/staged_call'
        image = live_capture
        ChiburuPrototype::RubyIR::StagedCall.new(image.fetch('box'), image.fetch('references'), File.dirname(entry))
      end
      unavailable = registrations.filter_map { |row| row['feature'] unless row['resolution'] == 'ruby' && row['path'] }
      query = query.merge('unavailable'=>unavailable)
      result = @stage_service.evaluate(query) { |ids| @edits.observe(ids) }
      @suspended_generator = query if result&.dig('load_request', 'require')
      result
    end
    def captured
      @captured ||= begin
        value=JSON.parse(File.read(paths.fetch('capture')))
        {'program'=>ChiburuPrototype::RubyIR::ProgramDraft.new(value.fetch('snapshot')),
         'rite'=>Base64.strict_decode64(value.fetch('rite')),'plan'=>value.fetch('plan')}
      end
    end
    def compile
      with_reference do
        program=@prepared ||= ChiburuPrototype::RubyIR::Program.new(JSON.parse(File.read(paths.fetch('prepared'))).fetch('snapshot'))
        wat, manifest=ChiburuWIT.compile_prepared(program,release:true,**@flags.transform_keys(&:to_sym))
        manifest['build_dependencies']={'external_tools'=>'tool versions and mrbc executable SHA-256',
          'core_reference'=>File.basename(paths.fetch('core')),'application'=>File.basename(paths.fetch('capture')),'prepared_ir'=>File.basename(paths.fetch('prepared')),
          'final_verification'=>'performed on a rebuild; checked output reused when all prerequisites are unchanged'}
        @checked={'wat'=>wat.to_s,'manifest'=>manifest}
        json_write(paths.fetch('checked'),@checked)
      end
    end
    def prepare
      with_reference do
        value=captured
        input = value.fetch('program')
        original = input.snapshot
        current = ChiburuPrototype::RubyIR::Preparation.prepare_capture(input, app_rite: value.fetch('rite'))
        draft = current.instance_of?(ChiburuPrototype::RubyIR::ProgramDraft)
        if Array(current.snapshot.dig('source_loader','autoloads')).any?
          require File.join(root,'capture/autoload_import')
          importer = ChiburuPrototype::RubyIR::AutoloadImport.new
          options = {normalize_heredocs: true, include_dependencies: false}
          options[:paths] = [] if @defer_import
          if draft
            manifest = importer.import_into(current, **options)
          else
            imported = importer.import(current, **options)
            current = imported.fetch('program')
            manifest = imported.fetch('manifest')
          end
          json_write(File.join(directory,'autoload-import.json'), manifest)
        end
        fields = {}
        fields['optional_request_fields'] = @optional_fields unless @optional_fields.empty?
        fields['request_field_names'] = @request_field_names if @request_field_names
        fields['required_request_fields'] = @required_request_fields if @required_request_fields
        fields['request_fields_utf8'] = true if @request_fields_utf8
        if draft
          current.update(fields)
          @prepared = @defer_import ? nil : current.publish
          @prepared_snapshot = @defer_import ? current.validated_snapshot : @prepared.snapshot
        else
          @prepared = fields.empty? ? current : current.revise(snapshot_changes: fields)
          @prepared_snapshot = @prepared.snapshot
        end
        digest = if @prepared && original.equal?(@prepared.snapshot)
          @prepared.digest
        elsif input.instance_of?(ChiburuPrototype::RubyIR::Program)
          input.digest
        else
          ChiburuPrototype::RubyIR.digest(original)
        end
        snapshot = @edits ? @edits.prepare(@prepared_snapshot, value) : @prepared_snapshot
        json_write(paths.fetch('prepared'),{'snapshot'=>snapshot,'input_program_digest'=>digest})
        @edits&.checkpoints&.store
      end
    end
    def checked
      @checked ||= JSON.parse(File.read(paths.fetch('checked')))
    end
    def assemble
      Tempfile.create(['.wasm-', '.tmp'],directory) do |file|
        output,status=Open3.capture2e(@wat2wasm,paths.fetch('wat'),'-o',file.path)
        raise ArgumentError,"WAT assembly failed: #{output}" unless status.success?
        file.close
        File.rename(file.path,paths.fetch('wasm'))
      end
    end
  end
end
