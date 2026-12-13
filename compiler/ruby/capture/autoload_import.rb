# frozen_string_literal: true
require_relative 'function_append'
require_relative 'program_draft'
require_relative 'source_compile_policy'
require_relative 'heredoc_literal_lowering'
require_relative '../chiburu/lib/autoload_source_importer'

module ChiburuPrototype
  module RubyIR
    # IR producer. Only loader metadata and the root's child list are mutable.
    # Compilation/lowering helpers are inherited from the unchanged contract
    # implementation; parity tests compare sidecars and manifests independently.
    class AutoloadImport < AutoloadSourceImporter
      def import(program, **options)
        append = FunctionAppend.new(program)
        source, additions, roots, units, report = collect(program.snapshot, **options)
        revision = append.publish(additions: additions, roots: roots, update_rlen: true,
          snapshot_changes: { 'source_loader'=>source })
        { 'program'=>revision, 'units'=>units, 'manifest'=>report,
          'changed_dependencies'=>revision.changed_dependencies(program) }
      end

      def import_into(draft, **options)
        source, additions, roots, _, report = collect(draft.snapshot, **options)
        draft.append(additions, roots, source)
        report
      end

      private

      def collect(snapshot, paths: nil, normalize_heredocs: false, include_dependencies: true)
        source = Marshal.load(Marshal.dump(snapshot.fetch('source_loader')))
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
            queue << call['resolved_path'] if include_dependencies && call['resolution'] == 'ruby' && call['resolved_path']
          end
        end
        if candidates.empty?
          return [source, [], [], [], manifest(snapshot, [], dependency_rows, resolved_source: source)]
        end
  
        next_id = snapshot.fetch('ireps').length
        additions = []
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
            compile_input = normalize_heredocs ? HeredocLiteralLowering.new(path, source_file.source) : source_file
            compiled_source = File.join(dir, "#{index}.rb")
            binary = File.join(dir, "#{index}.mrb")
            File.write(compiled_source, compile_input.source)
            output, status = Open3.capture2e(@mrbc, *SourceCompilePolicy.flags(path), '-g', '-o', binary, compiled_source)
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
              additions << record
              source['record_paths'][record['id'].to_s] = path
            end
            source['source_roots'][path] = base
            units << { 'path'=>path, 'sha256'=>original_sha, 'rite'=>sidecar,
              'rite_sha256'=>Digest::SHA256.hexdigest(sidecar),
              'compiled_source_sha256'=>compile_input.transformed_sha256,
              'source_file_literal_count'=>source_file.manifest.length,
              'first_irep'=>base, 'irep_count'=>records.length,
              'local_to_global_irep_ids'=>records.each_index.to_h { |local_index| [(local_index+1).to_s, base+local_index] } }
            callsites = lowerings(path, raw, lowering, regexp, keyword, super_lowering, load_path)
            file_row = {
              'path'=>path, 'source_kind'=>'ruby-source', 'sha256'=>original_sha,
              'source_bytes'=>raw.bytesize, 'transformed_sha256'=>compile_input.transformed_sha256,
              'callsites'=>callsites,
              'defined_constant_lowerings'=>lowering.manifest,
              'regexp_literal_encoding_sites'=>regexp.manifest,
              'keyword_default_local_lowerings'=>keyword.manifest,
              'implicit_super_block_lowerings'=>super_lowering.manifest,
              'source_file_literal_lowerings'=>source_file.manifest
            }
            plan['files'] << file_row
            if normalize_heredocs && !compile_input.manifest.empty?
              file_row['heredoc_literal_lowerings']=compile_input.manifest
              add_lowering_summary!(plan,'heredoc_literal_lowering',path,compile_input.input_sha256,
                compile_input.transformed_sha256,compile_input.manifest,'literals','input_sha256')
            end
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
              'compiled_source_sha256'=>compile_input.transformed_sha256 }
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
        unless include_dependencies
          available=source.fetch('source_roots').keys.to_set
          report['dependency_policy']='registered autoload roots only; optional dependencies are not bundled'
          report['unbundled_dependencies']=dependency_rows.select do |row|
            row['resolution']=='ruby' && !available.include?(row['resolved_path'])
          end.map{|row|row.slice('kind','feature','resolved_path','source_path','line')}.uniq
        end
        source['autoload_import'] = report
        [source, additions, roots.values, units, report]
      end
    end
  end
end
