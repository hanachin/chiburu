# frozen_string_literal: true
require 'base64'
require_relative 'source_compile_policy'
require_relative 'initialization_vm'
require_relative 'eval_query_plan'
require_relative '../chiburu/lib/project_capture'
require_relative '../chiburu/lib/source_file_literal_lowering'
module ChiburuPrototype
  module RubyIR
    # IR entry point; no global GuestVM replacement. Source compilation and
    # capture failure reporting preserve the reviewed ProjectCapture behavior.
    class ProjectCapture < ChiburuPrototype::ProjectCapture
      def initialize(mrbc: ENV['MRBC'], source_units: nil, erb_views: {}, prepared_sources: {})
        super(mrbc:mrbc)
        @source_units = source_units
        @erb_views = erb_views
        @prepared_sources = prepared_sources
      end

      # Let the mutable executor frame end before allocating immutable IR.
      # This also keeps IR conversion errors outside capture's guest-failure
      # reporting, just as conversion by a caller of the old API was.
      def capture(entry, **options)
        captured = capture_state(entry, **options)
        program = captured.delete('image').publish()
        program = EvalQueryPlan.apply(program)
        captured['plan'] = program.snapshot.fetch('source_loader').fetch('plan')
        captured.merge('program'=>program)
      end

      private
    def capture_state(entry, gemfile: nil, on_phase: nil, bootstrap_features: nil, load_path: nil, environment: {}, preload_constants: [])
      environment_values = validate_environment(environment)
      plan = SourceLoaderPlan.new(entry, gemfile: gemfile, bootstrap_features: bootstrap_features, load_path: load_path, prepared_sources: @prepared_sources).build
      plan['initial_environment'] = {'keys'=>environment_values.keys.sort, 'runtime_injection'=>'not_implemented'}
      on_phase&.call('plan', plan)
      units = []
      source_path_map = {}
      plan['defined_constant_lowering'] = []
      plan['regexp_literal_lowering'] = []
      plan['keyword_default_local_lowering'] = []
      plan['implicit_super_block_lowering'] = []
      plan['source_file_literal_lowering'] = []
      stage = 'compile_sources'
      bundle = nil
      vm = nil
      Dir.mktmpdir('chiburu-project-rite') do |dir|
        plan.fetch('files').each_with_index do |unit, index|
          next if unit.fetch('source_kind') == 'native'
          compiled = compile_source_unit(unit,index,dir,plan,source_path_map,on_phase)
          units << [unit.fetch('path'), compiled]
        end
        on_phase&.call('lowering', plan)
        stage = 'bundle_sources'
        bundle = RiteBundle.new(units, entry_path: plan.fetch('entry'), source_path_map: source_path_map)
        on_phase&.call('bundle', bundle)
        stage = 'compile_core'
        core_source = File.join(dir, 'core.rb')
        core_binary = File.join(dir, 'core.mrb')
        compile_core(core_source, core_binary)
        stage = 'install_core'
        vm = InitializationVM.new(bundle.bytes)
        vm.configure_source_loader(bundle, plan)
        vm.configure_guest_environment(environment_values)
        vm.install_core(File.binread(core_binary))
        stage = 'run_initialization'
        vm.run_initialization
        stage = 'preload_constants'
        vm.preload_constants(preload_constants)
        stage = 'capture_snapshot'
        image = vm.initialization_image(plan:plan,bundle_digest:Digest::SHA256.hexdigest(bundle.bytes))
        {'rite' => bundle.bytes, 'image' => image, 'plan' => plan,
         'initialization_ir' => vm.runtime_state.summary.merge('append_units'=>vm.runtime_functions.changes.dup)}
      end
    rescue Exception => error
      vm.cleanup_guest_host_files! if vm&.respond_to?(:cleanup_guest_host_files!)
      on_phase&.call('failure', {
        'initialization_ir' => vm&.runtime_state&.summary,
        'stage' => stage, 'exception_class' => error.class.name, 'message' => error.message,
        'source_loader' => vm && {
          'states' => vm.instance_variable_get(:@source_loader_states)&.transform_values(&:to_s),
          'events' => vm.instance_variable_get(:@source_loader_events)&.dup,
          'autoloads' => vm.instance_variable_get(:@source_autoloads)&.map { |(owner,name),entry| entry.merge('owner'=>owner,'name'=>name) }
        },
        'guest_frames' => vm && vm.instance_variable_get(:@last_guest_failure_frames)&.map do |frame|
          id=frame['irep']; pc=frame['pc']; path=vm.instance_variable_get(:@source_loader_record_paths)&.[](id)
          record=vm.instance_variable_get(:@rite)&.records&.[](id)
          frame.merge('source_path'=>path,'line'=>(record && path && pc ? vm.send(:source_loader_line,record,pc,path) : nil))
        end,
        'bundle_digest' => bundle && Digest::SHA256.hexdigest(bundle.bytes)
      })
      raise
    end

    # Persist the compiler result and its plan deltas together. The synthetic
    # entry lives in a new temporary directory on every capture, so only stable
    # source paths use the Rake unit store.
    def compile_source_unit(unit,index,dir,plan,source_path_map,on_phase)
      return compile_uncached_unit(unit,index,dir,plan,source_path_map,on_phase) unless @source_units && unit.fetch('path') != plan.fetch('entry') && !@erb_views.key?(unit.fetch('path')) && !@prepared_sources.key?(unit.fetch('path'))
      names=%w[callsites defined_constant_lowering regexp_literal_lowering keyword_default_local_lowering implicit_super_block_lowering source_file_literal_lowering]
      offsets=names.to_h { |name| [name,plan.fetch(name).length] }
      call_count=unit.fetch('callsites').length
      prior_paths=source_path_map.keys
      fresh=false
      payload=@source_units.fetch(unit.fetch('path')) do
        fresh=true
        bytes=compile_uncached_unit(unit,index,dir,plan,source_path_map,on_phase)
        {'rite'=>Base64.strict_encode64(bytes),
         'unit_fields'=>unit.slice('compiler_flags','transformed_sha256','defined_constant_lowerings','regexp_literal_encoding_sites','keyword_default_local_lowerings','implicit_super_block_lowerings','source_file_literal_lowerings'),
         'callsites'=>unit.fetch('callsites').drop(call_count),
         'plan_additions'=>names.to_h { |name| [name,plan.fetch(name).drop(offsets.fetch(name))] },
         'source_path_map'=>source_path_map.reject { |path,_| prior_paths.include?(path) }}
      end
      unless fresh
        unit.merge!(payload.fetch('unit_fields'))
        unit.fetch('callsites').concat(payload.fetch('callsites'))
        payload.fetch('plan_additions').each { |name,rows| plan.fetch(name).concat(rows) }
        source_path_map.merge!(payload.fetch('source_path_map'))
        on_phase&.call('lowering',plan)
      end
      Base64.strict_decode64(payload.fetch('rite'))
    end

    def compilation_source(unit, source)
      path = unit.fetch('path')
      return File.read(@prepared_sources.fetch(path), encoding: 'UTF-8') if @prepared_sources.key?(path)
      return source unless (directory = @erb_views[path])

      require_relative 'erb_views'
      ErbViews.new(path, directory).expand(source)
    end

    def compile_uncached_unit(unit,index,dir,plan,source_path_map,on_phase)
      raw_source = File.binread(unit.fetch('path')).force_encoding(Encoding::UTF_8)
      original_source = compilation_source(unit, raw_source)
      lowering = DefinedConstantLowering.new(unit.fetch('path'), original_source)
      regexp_lowering = RegexpLiteralLowering.new(unit.fetch('path'), lowering.source,
        source_sha256: lowering.original_sha256, original_source: original_source,
        prior_replacements: lowering.replacements)
      keyword_lowering = KeywordDefaultLocalLowering.new(unit.fetch('path'),regexp_lowering.source)
      super_lowering = ImplicitSuperBlockLowering.new(unit.fetch('path'),keyword_lowering.source)
      source_file = SourceFileLiteralLowering.new(unit.fetch('path'),super_lowering.source)
      unit['transformed_sha256'] = source_file.transformed_sha256
      unit['source_file_literal_lowerings'] = source_file.manifest
      plan['source_file_literal_lowering'] << {'path'=>unit.fetch('path'),'expressions'=>source_file.manifest} unless source_file.manifest.empty?
      unit['defined_constant_lowerings'] = lowering.manifest
      unit.fetch('callsites').concat(lowering.manifest)
      plan['callsites'].concat(lowering.manifest)
      unit['regexp_literal_encoding_sites'] = regexp_lowering.manifest
      unit.fetch('callsites').concat(regexp_lowering.manifest)
      plan['callsites'].concat(regexp_lowering.manifest)
      plan['regexp_literal_lowering'] << {
        'path'=>unit.fetch('path'), 'original_sha256'=>regexp_lowering.original_sha256,
        'transformed_sha256'=>regexp_lowering.transformed_sha256,
        'expressions'=>regexp_lowering.manifest
      } unless regexp_lowering.manifest.empty?
      unit['keyword_default_local_lowerings']=keyword_lowering.manifest
      plan['keyword_default_local_lowering'] << {
        'path'=>unit.fetch('path'),'input_sha256'=>regexp_lowering.transformed_sha256,
        'transformed_sha256'=>keyword_lowering.transformed_sha256,
        'reads'=>keyword_lowering.manifest
      } unless keyword_lowering.manifest.empty?
      unit['implicit_super_block_lowerings'] = super_lowering.manifest
      plan['implicit_super_block_lowering'] << {
        'path'=>unit.fetch('path'),'input_sha256'=>keyword_lowering.transformed_sha256,
        'transformed_sha256'=>super_lowering.transformed_sha256,
        'super_calls'=>super_lowering.manifest
      } unless super_lowering.manifest.empty?
      plan['defined_constant_lowering'] << {
        'path'=>unit.fetch('path'), 'original_sha256'=>lowering.original_sha256,
        'transformed_sha256'=>lowering.transformed_sha256,
        'expressions'=>lowering.manifest
      } unless lowering.manifest.empty?
      # Persist each source's lowering manifest as it is processed. A
      # later unsupported defined? form should still leave a useful plan.
      on_phase&.call('lowering', plan)
      compile_path = unit.fetch('path')
      if original_source != raw_source || lowering.transformed_sha256 != lowering.original_sha256 || regexp_lowering.transformed_sha256 != regexp_lowering.original_sha256 || keyword_lowering.transformed_sha256 != regexp_lowering.transformed_sha256 || super_lowering.transformed_sha256 != keyword_lowering.transformed_sha256 || source_file.transformed_sha256 != super_lowering.transformed_sha256
        compile_path = File.join(dir, "lowered-#{index}.rb")
        File.write(compile_path, source_file.source)
        source_path_map[compile_path] = unit.fetch('path')
    end
      binary = File.join(dir, "unit-#{index}.mrb")
      unit['compiler_flags']=SourceCompilePolicy.flags(unit.fetch('path'))
      stdout, status = Open3.capture2e(@mrbc, *unit['compiler_flags'], '-g', '-o', binary, compile_path)
      raise ArgumentError, "mrbc failed for #{unit.fetch('path')}: #{stdout}" unless status.success?
      compiled=File.binread(binary)
      compiled=KeywordDefaultLocalLowering.normalize_rite(compiled,keyword_lowering.manifest)
      compiled=ImplicitSuperBlockLowering.normalize_rite(compiled,super_lowering.manifest)
      compiled
    end

    def compile_core(source_path, binary_path)
      File.write(source_path, CoreLibrarySource.source)
      core_log, core_status = Open3.capture2e(@mrbc, '-o', binary_path, source_path)
      raise ArgumentError, "core mrbc failed: #{core_log}" unless core_status.success?
    end

    end
  end
end
