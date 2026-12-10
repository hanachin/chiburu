# frozen_string_literal: true
require_relative 'mruby_source_syntax'
require 'digest'
require 'json'
require 'open3'
require 'set'
require 'tmpdir'
require_relative 'source_loader_plan'
require_relative 'defined_constant_lowering'
require_relative 'regexp_literal_lowering'
require_relative 'keyword_default_local_lowering'
require_relative 'implicit_super_block_lowering'
require_relative 'source_file_literal_lowering'
require_relative 'rite_lite'
require_relative 'rite_bundle'

module ChiburuPrototype
  # Opt-in, inert compiler import for already registered Ruby autoload targets.
  # The original capture RITE remains the prefix and retains its digest. New
  # standalone RITE units and their ID map are explicit sidecars; callers must
  # pass the returned snapshot to the compiler and preserve those sidecars.
  class AutoloadSourceImporter
    VERSION = 'autoload-inert-import-v1'

    def initialize(mrbc: ENV.fetch('MRBC'))
      raise ArgumentError, 'mrbc 4.0 is required' unless File.executable?(mrbc)
      version, status = Open3.capture2e(mrbc, '--version')
      raise ArgumentError, "mrbc 4.0 required, got #{version.strip}" unless status.success? && version.include?('mruby 4.0')
      @mrbc = mrbc
    end

    # `paths` is an optional allowlist; absent means all registered Ruby
    # autoload targets which resolve to an existing local source file.
    def import(snapshot, paths: nil)
      copy = JSON.parse(JSON.generate(snapshot))
      source = copy.fetch('source_loader')
      plan = source.fetch('plan')
      rows = Array(source['autoloads'])
      load_path = Array(plan['load_path']).map { |directory| File.expand_path(directory) }
      rows.each do |row|
        next unless row['resolution'] == 'unresolved' && row['feature'].is_a?(String)
        path, resolution = SourceLoaderPlan.resolve_runtime('autoload', row['feature'], load_path)
        row['path'], row['resolution'] = path, resolution
      end
      wanted = paths && Array(paths).map { |path| File.realpath(path) }.to_set
      seeds = rows.filter_map do |row|
        path = row['path']
        next unless row['resolution'] == 'ruby' && path && File.file?(path)
        real = File.realpath(path)
        next if wanted && !wanted.include?(real)
        real
      end.uniq.sort
      existing_rows = Array(plan['files']).filter_map { |row| row['path'] }.to_set
      candidates = []; queue = seeds.dup; dependency_rows = []
      until queue.empty?
        path = queue.shift
        next if existing_rows.include?(path) || candidates.include?(path)
        candidates << path
        raw = File.binread(path).force_encoding(Encoding::UTF_8)
        calls = source_calls(path, raw, load_path)
        calls.each do |call|
          dependency_rows << call
          queue << call['resolved_path'] if call['resolution'] == 'ruby' && call['resolved_path']
        end
      end
      return { 'snapshot'=>copy, 'units'=>[], 'manifest'=>manifest(snapshot, [], dependency_rows, resolved_source: source) } if candidates.empty?

      next_id = copy.fetch('ireps').length
      units = []
      imported = []
      source['record_paths'] ||= {}
      source['source_roots'] ||= {}
      source['query_sites'] ||= []
      source['environment_sites'] ||= []
      plan['files'] ||= []
      plan['callsites'] ||= []
      plan['source_file_literal_lowering'] ||= []

      Dir.mktmpdir('chiburu-autoload-import') do |dir|
        candidates.each_with_index do |path, index|
          raw = File.binread(path).force_encoding(Encoding::UTF_8)
          original_sha = Digest::SHA256.hexdigest(raw.b)
          lowering = DefinedConstantLowering.new(path, raw)
          regexp = RegexpLiteralLowering.new(path, lowering.source,
            source_sha256: lowering.original_sha256, original_source: raw,
            prior_replacements: lowering.replacements)
          keyword = KeywordDefaultLocalLowering.new(path, regexp.source)
          super_lowering = ImplicitSuperBlockLowering.new(path, keyword.source)
          source_file = SourceFileLiteralLowering.new(path, super_lowering.source)
          compiled_source = File.join(dir, "#{index}.rb")
          binary = File.join(dir, "#{index}.mrb")
          File.write(compiled_source, source_file.source)
          output, status = Open3.capture2e(@mrbc, '-g', '-o', binary, compiled_source)
          raise Unsupported, "autoload target compile failed: #{path}: #{output}" unless status.success?
          bytes = File.binread(binary)
          bytes = KeywordDefaultLocalLowering.normalize_rite(bytes, keyword.manifest)
          bytes = ImplicitSuperBlockLowering.normalize_rite(bytes, super_lowering.manifest)
          sidecar = RiteBundle.new([[path, bytes]], entry_path: path,
            source_path_map: { compiled_source=>path }).bytes
          records = RiteLite.new(sidecar).records.drop(1)
          base = next_id
          json_records = JSON.parse(JSON.generate(records))
          json_records.each do |record|
            record['id'] += base - 1
            record['children'].map! { |child| child + base - 1 }
            copy['ireps'] << record
            source['record_paths'][record['id'].to_s] = path
          end
          source['source_roots'][path] = base
          copy['ireps'][0]['children'] << base
          copy['ireps'][0]['rlen'] += 1
          units << { 'path'=>path, 'sha256'=>original_sha, 'rite'=>sidecar,
            'rite_sha256'=>Digest::SHA256.hexdigest(sidecar),
            'compiled_source_sha256'=>source_file.transformed_sha256,
            'source_file_literal_count'=>source_file.manifest.length,
            'first_irep'=>base, 'irep_count'=>records.length,
            'local_to_global_irep_ids'=>records.each_index.to_h { |local_index| [(local_index+1).to_s, base+local_index] } }
          callsites = lowerings(path, raw, lowering, regexp, keyword, super_lowering, load_path)
          file_row = {
            'path'=>path, 'source_kind'=>'ruby-source', 'sha256'=>original_sha,
            'source_bytes'=>raw.bytesize, 'transformed_sha256'=>source_file.transformed_sha256,
            'callsites'=>callsites,
            'defined_constant_lowerings'=>lowering.manifest,
            'regexp_literal_encoding_sites'=>regexp.manifest,
            'keyword_default_local_lowerings'=>keyword.manifest,
            'implicit_super_block_lowerings'=>super_lowering.manifest,
            'source_file_literal_lowerings'=>source_file.manifest
          }
          plan['files'] << file_row
          plan['callsites'].concat(callsites)
          add_lowering_summary!(plan, 'defined_constant_lowering', path, lowering.original_sha256,
            lowering.transformed_sha256, lowering.manifest)
          add_lowering_summary!(plan, 'regexp_literal_lowering', path, regexp.original_sha256,
            regexp.transformed_sha256, regexp.manifest)
          add_lowering_summary!(plan, 'keyword_default_local_lowering', path, regexp.transformed_sha256,
            keyword.transformed_sha256, keyword.manifest, 'reads', 'input_sha256')
          add_lowering_summary!(plan, 'implicit_super_block_lowering', path, keyword.transformed_sha256,
            super_lowering.transformed_sha256, super_lowering.manifest, 'super_calls', 'input_sha256')
          add_lowering_summary!(plan, 'source_file_literal_lowering', path, super_lowering.transformed_sha256,
            source_file.transformed_sha256, source_file.manifest, 'literals', 'input_sha256')
          append_query_sites!(source, json_records, callsites)
          append_environment_sites!(source, json_records, path)
          imported << { 'path'=>path, 'sha256'=>original_sha, 'first_irep'=>base,
            'rite_sha256'=>Digest::SHA256.hexdigest(sidecar), 'irep_count'=>records.length,
            'local_to_global_irep_ids'=>records.each_index.to_h { |local_index| [(local_index+1).to_s, base+local_index] },
            'query_sites'=>callsites.count { |row| row['kind'].to_s.start_with?('defined_') || row['kind']=='regexp_literal' },
            'source_file_literal_count'=>source_file.manifest.length,
            'compiled_source_sha256'=>source_file.transformed_sha256 }
          next_id += records.length
        end
      end

      roots = imported.to_h { |row| [row['path'], row['first_irep']] }
      rows.each do |row|
        next unless row['path'] && roots.key?(File.expand_path(row['path']))
        row['path'] = File.expand_path(row['path'])
        row['resolution'] = 'ruby'
      end
      Array(plan['callsites']).each do |call|
        next unless call['kind']=='autoload'
        descriptor = rows.find { |row| row['name']==call['constant'] && row['feature']==call['feature'] }
        next unless descriptor
        call['resolved_path'], call['resolution'] = descriptor['path'], descriptor['resolution']
      end
      plan['closure']['compiled_ruby_files'] = plan.fetch('files').count { |row| row['source_kind']=='ruby-source' }
      plan['closure']['dynamic_callsites'] = plan.fetch('callsites').count { |row| row['resolution']=='dynamic' }
      plan['closure']['unresolved_literal_callsites'] = plan.fetch('callsites').count { |row| row['resolution']=='unresolved' }
      plan['closure']['native_callsites'] = plan.fetch('callsites').count { |row| row['resolution']=='native' }
      plan['closure']['is_complete'] = plan.fetch('callsites').none? { |row| %w[dynamic unresolved native].include?(row['resolution']) }
      plan['closure']['autoload_import'] = VERSION
      report = manifest(snapshot, imported, dependency_rows, resolved_source: source)
      source['autoload_import'] = report
      { 'snapshot'=>copy, 'units'=>units, 'manifest'=>report }
    end

    private

    def lowerings(path, raw, lowering, regexp, keyword, super_lowering, load_path)
      calls = []
      calls.concat(lowering.manifest)
      calls.concat(regexp.manifest)
      calls.concat(SourceLoaderPlan::Calls.new(path, raw).tap do |visitor|
        begin
          require 'prism'
          result = MrubySourceSyntax.parse(raw, filepath: path)
          raise ArgumentError, "#{path}: imported Ruby failed Prism parse" unless result.success?
          visitor.visit(result.value)
        end
      end.items)
      calls.each do |row|
        row['source_path'] = path
        row['source_sha256'] = Digest::SHA256.hexdigest(raw.b)
        resolve_callsite!(row, load_path)
      end
      calls
    end

    def source_calls(path, raw, load_path)
      require 'prism'
      result = MrubySourceSyntax.parse(raw, filepath: path)
      raise ArgumentError, "#{path}: imported Ruby parse failed: #{result.errors.map(&:message).join('; ')}" unless result.success?
      calls = SourceLoaderPlan::Calls.new(path, raw)
      calls.visit(result.value)
      calls.items.each { |row| resolve_callsite!(row, load_path) }
      calls.items
    end

    def resolve_callsite!(row, load_path)
      return row unless row['literal']
      feature = row['feature']
      return row unless feature
      caller = row['source_path']
      path, resolution = SourceLoaderPlan.resolve_runtime(row['kind'], feature, load_path, caller_path: caller)
      row['resolved_path'], row['resolution'] = path, resolution
      row
    rescue ArgumentError
      row['resolution'] = 'unresolved'
      row
    end

    def append_query_sites!(source, records, callsites)
      callsites.each do |call|
        next unless call['kind'].to_s.start_with?('defined_') || call['kind']=='regexp_literal'
        selector = call['synthetic_name']
        next unless selector
        records.each do |record|
          ins = record['instructions'].find do |instruction|
            %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(instruction['op']) &&
              record['symbols'][instruction['args'][1]] == selector
          end
          next unless ins
          source['query_sites'] << call.merge('irep'=>record['id'], 'pc'=>ins['pc'])
        end
      end
    end

    def append_environment_sites!(source, records, path)
      records.each do |record|
        record['instructions'].each do |ins|
          next unless ins['op']=='GETCONST' && record['symbols'][ins['args'][1]]=='ENV'
          source['environment_sites'] << {'irep'=>record['id'], 'pc'=>ins['pc'], 'source_path'=>path, 'line'=>nil}
        end
      end
    end

    def add_lowering_summary!(plan, key, path, input_sha, output_sha, rows, label = 'expressions', input_label = 'original_sha256')
      return if rows.empty?
      plan[key] ||= []
      plan[key] << {'path'=>path, input_label=>input_sha,
        'transformed_sha256'=>output_sha, label=>rows}
    end

    def manifest(snapshot, imported, dependencies = [], resolved_source: nil)
      source=resolved_source || snapshot.fetch('source_loader',{})
      imported_paths=imported.map{|row|File.expand_path(row.fetch('path'))}.to_set
      saved_paths=Array(source.dig('plan','files')).filter_map{|row|row['path']}.map{|path|File.expand_path(path)}.to_set
      autoload_targets=Array(source['autoloads']).map do |row|
        path=row['path'] && File.expand_path(row['path'])
        disposition=if path && imported_paths.include?(path)
          ['imported','compiled into an inert sidecar']
        elsif path && saved_paths.include?(path)
          ['already_in_saved_plan','source root already exists in the captured compilation plan']
        elsif path && File.file?(path)
          ['not_imported','target exists but was outside the importer selection']
        elsif row['resolution']=='native'
          ['native','target is native or provided by a native extension']
        else
          ['unresolved','no readable local Ruby source target was resolved']
        end
        row.slice('owner','name','feature','path','resolution').merge('disposition'=>disposition[0],'reason'=>disposition[1])
      end
      {
        'version'=>VERSION,
        'original_rite_sha256'=>snapshot.fetch('source_digest'),
        'original_irep_count'=>snapshot.fetch('ireps').length,
        'autoload_descriptor_count'=>autoload_targets.length,
        'autoload_targets'=>autoload_targets,
        'imported'=>imported,
        'initializer_execution'=>'none; source compiled and linked as inert RITE records only',
        'dependencies'=>dependencies.uniq.map { |row| row.slice('kind','feature','resolution','resolved_path','source_path','line') },
        'native_dependencies'=>dependencies.select { |row| row['resolution']=='native' }.map { |row| row.slice('kind','feature','resolved_path','source_path','line') }.uniq,
        'unresolved_dependencies'=>dependencies.select { |row| %w[unresolved dynamic].include?(row['resolution']) }.map { |row| row.slice('kind','feature','resolution','source_path','line') }.uniq
      }
    end
  end
end
