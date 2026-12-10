# frozen_string_literal: true
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'source_loader_plan'
require_relative 'defined_constant_lowering'
require_relative 'keyword_default_local_lowering'
require_relative 'implicit_super_block_lowering'
require_relative 'regexp_literal_lowering'
require_relative 'rite_bundle'
require_relative 'guest_vm'
require_relative 'core_library_source'

module ChiburuPrototype
  class ProjectCapture
    def initialize(mrbc: ENV['MRBC'])
      @mrbc = mrbc
      raise ArgumentError, 'MRBC environment variable is required (mruby 4.0)' unless @mrbc && File.executable?(@mrbc)
      version, status = Open3.capture2e(@mrbc, '--version')
      raise ArgumentError, "mrbc 4.0 required, got #{version.strip}" unless status.success? && version.include?('mruby 4.0')
    end

    def capture(entry, gemfile: nil, on_phase: nil, bootstrap_features: nil, load_path: nil, environment: {})
      environment_values = validate_environment(environment)
      plan = SourceLoaderPlan.new(entry, gemfile: gemfile, bootstrap_features: bootstrap_features, load_path: load_path).build
      plan['initial_environment'] = {'keys'=>environment_values.keys.sort, 'runtime_injection'=>'not_implemented'}
      on_phase&.call('plan', plan)
      units = []
      source_path_map = {}
      plan['defined_constant_lowering'] = []
      plan['regexp_literal_lowering'] = []
      plan['keyword_default_local_lowering'] = []
      plan['implicit_super_block_lowering'] = []
      stage = 'compile_sources'
      bundle = nil
      vm = nil
      Dir.mktmpdir('chiburu-project-rite') do |dir|
        plan.fetch('files').each_with_index do |unit, index|
          next if unit.fetch('source_kind') == 'native'
          original_source = File.binread(unit.fetch('path')).force_encoding(Encoding::UTF_8)
          lowering = DefinedConstantLowering.new(unit.fetch('path'), original_source)
          regexp_lowering = RegexpLiteralLowering.new(unit.fetch('path'), lowering.source,
            source_sha256: lowering.original_sha256, original_source: original_source,
            prior_replacements: lowering.replacements)
          keyword_lowering = KeywordDefaultLocalLowering.new(unit.fetch('path'),regexp_lowering.source)
          super_lowering = ImplicitSuperBlockLowering.new(unit.fetch('path'),keyword_lowering.source)
          unit['transformed_sha256'] = super_lowering.transformed_sha256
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
          if lowering.transformed_sha256 != lowering.original_sha256 || regexp_lowering.transformed_sha256 != regexp_lowering.original_sha256 || keyword_lowering.transformed_sha256 != regexp_lowering.transformed_sha256 || super_lowering.transformed_sha256 != keyword_lowering.transformed_sha256
            compile_path = File.join(dir, "lowered-#{index}.rb")
            File.write(compile_path, super_lowering.source)
            source_path_map[compile_path] = unit.fetch('path')
          end
          binary = File.join(dir, "unit-#{index}.mrb")
          stdout, status = Open3.capture2e(@mrbc, '-g', '-o', binary, compile_path)
          raise ArgumentError, "mrbc failed for #{unit.fetch('path')}: #{stdout}" unless status.success?
          compiled=File.binread(binary)
          compiled=KeywordDefaultLocalLowering.normalize_rite(compiled,keyword_lowering.manifest)
          compiled=ImplicitSuperBlockLowering.normalize_rite(compiled,super_lowering.manifest)
          units << [unit.fetch('path'), compiled]
        end
        on_phase&.call('lowering', plan)
        stage = 'bundle_sources'
        bundle = RiteBundle.new(units, entry_path: plan.fetch('entry'), source_path_map: source_path_map)
        on_phase&.call('bundle', bundle)
        stage = 'compile_core'
        core_source = File.join(dir, 'core.rb')
        core_binary = File.join(dir, 'core.mrb')
        File.write(core_source, CoreLibrarySource.source)
        core_log, core_status = Open3.capture2e(@mrbc, '-o', core_binary, core_source)
        raise ArgumentError, "core mrbc failed: #{core_log}" unless core_status.success?
        stage = 'install_core'
        vm = GuestVM.new(bundle.bytes)
        vm.configure_source_loader(bundle, plan)
        vm.configure_guest_environment(environment_values)
        vm.install_core(File.binread(core_binary))
        stage = 'run_initialization'
        vm.run_initialization
        stage = 'capture_snapshot'
        snapshot = vm.snapshot
        snapshot['source_loader']['plan'] = plan
        snapshot['source_loader']['bundle_digest'] = Digest::SHA256.hexdigest(bundle.bytes)
        {'rite' => bundle.bytes, 'snapshot' => snapshot, 'plan' => plan}
      end
    rescue Exception => error
      on_phase&.call('failure', {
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

    private

    def validate_environment(environment)
      raise ArgumentError, 'environment must be a Hash of String keys and String/nil values' unless environment.is_a?(Hash)
      environment.each_with_object({}) do |(key, value), result|
        unless key.is_a?(String) && !key.empty? && !key.include?("\0") && !key.include?('=')
          raise ArgumentError, 'invalid guest environment key'
        end
        unless value.nil? || value.is_a?(String)
          raise ArgumentError, 'guest environment values must be String or nil'
        end
        next if value.nil?
        raise ArgumentError, 'guest environment value contains NUL' if value.include?("\0")
        result[key.dup] = value.dup
      end
    end
  end
end
