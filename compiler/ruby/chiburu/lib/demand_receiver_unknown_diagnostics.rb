# frozen_string_literal: true

require 'digest'
require 'json'
require 'pathname'
require_relative 'core_operations'

module ChiburuPrototype
  # Additive, post-query diagnostics. This code never feeds reachability or
  # retention decisions. Every serialized uncertainty remains an obligation.
  module DemandReceiverUnknownDiagnostics
    VERSION = 'demand-receiver-unknown-diagnostics-v1'
    RUNTIME_EVIDENCE_SCHEMA = 'chiburu-runtime-evidence-v1'
    CATEGORIES = %w[analysis_improvement native_implementation native_contract_audit runtime_compatibility undecided].freeze
    SEND_OPS = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    REPORT_LOCATION = /\bIREP\s+(\d+)\s+pc\s+(\d+)\b/

    module_function

    def analyze(report:, snapshot: nil, report_bytes: nil, snapshot_bytes: nil,
      report_sha256: nil, snapshot_sha256: nil, runtime_evidence: nil, project_root: nil)
      Analyzer.new(report: report, snapshot: snapshot,
        report_bytes: report_bytes, snapshot_bytes: snapshot_bytes,
        report_sha256: report_sha256, snapshot_sha256: snapshot_sha256,
        runtime_evidence: runtime_evidence,
        project_root: project_root || File.expand_path('..', __dir__)).analyze
    end

    def markdown(result)
      labels = {
        'analysis_improvement' => '解析の改善',
        'native_implementation' => 'ネイティブ実装',
        'native_contract_audit' => 'ネイティブ契約の監査',
        'runtime_compatibility' => '実行時互換性',
        'undecided' => '証拠不足'
      }
      lines = [
        '# Unknown 診断',
        '',
        'このレポートは診断専用です。到達可能性や保持判断には使用しません。',
        '',
        "- 保持許可: `#{result['retention_authorized']}`",
        "- 削除許可: `#{result['removal_authorized']}`",
        "- Unknown 義務: #{result.dig('summary', 'obligations')}",
        "- Query の `unknown_sites`: #{result.dig('query_metrics', 'raw_query_metrics', 'unknown_sites')} (receiver/dispatch 未解決サイト数。すべての Unknown 件数ではありません)",
        "- Snapshot 結合: `#{result.dig('bindings', 'snapshot', 'status')}`",
        '',
        '## 分類',
        '',
        '| ID | 分類 | 出典 | 根拠 | 不足している証拠 | 次の作業 |',
        '|---|---|---|---|---|---|'
      ]
      result.fetch('obligations').each do |item|
        categories = item.fetch('actions').map { |action| labels.fetch(action['category'], action['category']) }.uniq.join('、')
        source = "#{item['source_kind']} `#{item['source_pointer']}`"
        basis = item.fetch('actions').map { |action| action['basis'] }.compact.uniq.join(' / ')
        missing = item.fetch('actions').flat_map { |action| Array(action['missing_proof']) }.uniq.join(' / ')
        next_action = item.fetch('actions').map { |action| action['next_action'] }.compact.uniq.join(' / ')
        lines << [item['id'], categories, source, basis, missing, next_action].map { |cell| markdown_cell(cell) }.join(' | ').prepend('| ').concat(' |')
      end
      if result.fetch('obligations').empty?
        lines << '| — | — | — | Unknown 義務はありません | — | — |'
      end
      lines << ''
      lines << '## 別枠のネイティブ候補監査'
      lines << ''
      if result.fetch('native_candidates').empty?
        lines << '構造条件を満たす候補は確認できませんでした。'
      else
        lines << 'この候補一覧はUnknown義務への分類とは別です。Unknownとの位置だけの一致では因果リンクを作りません。'
        result.fetch('native_candidates').each do |candidate|
          lines << "- `#{candidate['candidate_id']}`: #{candidate['status']}。位置が一致する Unknown は #{candidate['location_associated_unknown_occurrences']} 件、因果リンクは #{candidate['causally_linked_unknown_occurrences']} 件です。#{candidate['next_action']}"
        end
      end
      lines << ''
      lines << 'Unknown の原文と JSON Pointer は JSON 出力の `obligations` に保存されています。'
      lines.join("\n") + "\n"
    end

    def markdown_cell(value)
      value.to_s.gsub('|', '\\|').gsub("\n", ' ').gsub('`', "'")
    end
    private_class_method :markdown_cell

    class Analyzer
      def initialize(report:, snapshot:, report_bytes:, snapshot_bytes:, report_sha256:, snapshot_sha256:,
        runtime_evidence:, project_root:)
        raise ArgumentError, 'report must be a JSON object' unless report.is_a?(Hash)
        raise ArgumentError, 'snapshot must be a JSON object when provided' if snapshot && !snapshot.is_a?(Hash)

        @report = report
        @snapshot = snapshot
        @report_sha256, @report_digest_binding = bind_input_digest('report', report, report_bytes, report_sha256)
        @snapshot_sha256, @snapshot_digest_binding = if snapshot
          bind_input_digest('snapshot', snapshot, snapshot_bytes, snapshot_sha256)
        else
          [nil, {'status' => 'absent', 'reason' => 'no normalized snapshot was supplied'}]
        end
        @runtime_evidence = runtime_evidence
        @project_root = File.realpath(project_root)
        @obligations = []
        @obligation_keys = {}
        @evidence_gaps = []
        @site_rows = []
        @site_by_location = Hash.new { |hash, key| hash[key] = [] }
        @instruction_index = {}
        @query_source_binding = bind_query_source
        @snapshot_binding = bind_snapshot
        @report_input_verified = %w[verified verified_assertion computed_from_object].include?(@report_digest_binding['status'])
        @snapshot_verified = @report_input_verified && @snapshot_binding['status'] == 'verified' &&
          @query_source_binding['status'] == 'verified'
        unless @report_input_verified
          @evidence_gaps << {'kind' => 'report_input_binding_invalid', 'pointer' => '/input/report_sha256',
            'reason' => @report_digest_binding['reason'] || 'report bytes do not match the asserted digest'}
        end
        unless %w[verified verified_assertion].include?(@query_source_binding['status'])
          @evidence_gaps << {'kind' => 'query_source_unverified', 'pointer' => '/diagnostic_provenance/query_sha256',
            'reason' => @query_source_binding['reason'] || 'query source digest is not authenticated'}
        end
        unless %w[verified].include?(@snapshot_binding['status']) || @snapshot_binding['status'] == 'absent'
          @evidence_gaps << {'kind' => 'snapshot_binding_invalid', 'pointer' => '/snapshot',
            'reason' => @snapshot_binding['reason'] || 'snapshot provenance or metadata did not verify'}
        end
        index_sites
        index_instructions if @snapshot_verified
        @runtime_binding = bind_runtime_evidence
      end

      def analyze
        collect_top_level_unknowns
        collect_sites
        collect_control_outcomes
        collect_rescue_checks
        collect_fallback
        collect_unindexed_unknown_facts
        candidates = audit_native_candidates
        @obligations.each { |obligation| classify(obligation, candidates) }
        {
          'version' => VERSION,
          'input' => {
            'report_sha256' => @report_sha256,
            'report_digest_basis' => @report_digest_binding['basis'],
            'query_sha256' => @report.dig('diagnostic_provenance', 'query_sha256'),
            'query_version' => @report['version'],
            'input_profile' => @report['input_profile']
          },
          'bindings' => {'report' => @report_digest_binding, 'query_source' => @query_source_binding,
            'snapshot' => @snapshot_binding,
            'runtime_evidence' => @runtime_binding},
          'query_state' => {'query_finished' => @report['query_finished'], 'fallback' => @report['fallback'],
            'retention_authorized' => @report['retention_authorized']},
          'query_metrics' => metrics_projection,
          'obligations' => @obligations,
          'native_candidates' => candidates,
          'native_implementation_policy' => 'Per-Unknown native implementation actions require a reviewed, authenticated wrapper-to-Unknown linkage. Structurally verified method candidates are reported separately and do not add observed Unknown coverage.',
          'evidence_gaps' => @evidence_gaps.uniq,
          'summary' => summary,
          'retention_authorized' => false,
          'removal_authorized' => false
        }
      end

      private

      def normalize_sha(value)
        value if value.is_a?(String) && /\A[0-9a-f]{64}\z/i.match?(value)
      end

      # Explicit digests are assertions, never authority. A digest is usable
      # only when computed from the actual bytes, or from the deterministic
      # serialization used by the project evidence writer.
      def bind_input_digest(label, object, bytes, asserted_sha)
        if bytes
          parsed = JSON.parse(bytes)
          unless canonical(parsed) == canonical(object)
            digest = Digest::SHA256.hexdigest(bytes)
            return [digest, {'status' => 'object_bytes_mismatch', 'basis' => 'raw_file_bytes',
              'sha256' => digest, 'reason' => "#{label} bytes do not decode to the supplied object"}]
          end
          digest = Digest::SHA256.hexdigest(bytes)
          basis = 'raw_file_bytes'
          status = 'verified'
        else
          digest = pretty_digest(object)
          basis = 'deterministic_pretty_json'
          status = 'computed_from_object'
        end
        if asserted_sha
          unless normalize_sha(asserted_sha) && asserted_sha.downcase == digest.downcase
            return [digest, {'status' => 'digest_assertion_mismatch', 'basis' => basis,
              'sha256' => digest, 'asserted_sha256' => asserted_sha,
              'reason' => "supplied #{label} digest does not match the computed content digest"}]
          end
          status = 'verified_assertion'
        end
        [digest, {'status' => status, 'basis' => basis, 'sha256' => digest}]
      rescue JSON::ParserError => error
        digest = bytes && Digest::SHA256.hexdigest(bytes)
        [digest, {'status' => 'invalid_json_bytes', 'basis' => 'raw_file_bytes', 'sha256' => digest,
          'reason' => "#{label} bytes are invalid JSON: #{error.message}"}]
      end

      def canonical(value)
        case value
        when Hash
          value.keys.sort_by(&:to_s).each_with_object({}) { |key, result| result[key] = canonical(value[key]) }
        when Array
          value.map { |item| canonical(item) }
        else
          value
        end
      end

      def canonical_digest(value)
        Digest::SHA256.hexdigest(JSON.generate(canonical(value)))
      end

      def pretty_digest(value)
        Digest::SHA256.hexdigest(JSON.pretty_generate(value) + "\n")
      end

      def bind_snapshot
        expected = @report.dig('diagnostic_provenance', 'normalized_snapshot_sha256')
        return {'status' => 'absent', 'reason' => 'no normalized snapshot was supplied'} unless @snapshot
        unless %w[verified verified_assertion computed_from_object].include?(@report_digest_binding['status'])
          return {'status' => 'report_input_unverified', 'digest_binding' => @report_digest_binding,
            'reason' => 'query report object is not bound to its bytes or deterministic serialization'}
        end
        unless %w[verified verified_assertion computed_from_object].include?(@snapshot_digest_binding['status'])
          return {'status' => 'input_binding_invalid', 'digest_binding' => @snapshot_digest_binding,
            'reason' => 'snapshot object is not bound to the supplied bytes or deterministic serialization'}
        end
        return {'status' => 'unbound_legacy', 'reason' => 'query report does not carry normalized snapshot provenance'} unless normalize_sha(expected)
        return {'status' => 'digest_unavailable', 'reason' => 'snapshot bytes could not be hashed'} unless @snapshot_sha256
        if expected.downcase != @snapshot_sha256.downcase
          return {'status' => 'digest_mismatch', 'expected_sha256' => expected,
            'actual_sha256' => @snapshot_sha256, 'reason' => 'snapshot hash differs from query provenance'}
        end
        metadata_errors = snapshot_metadata_errors
        unless metadata_errors.empty?
          return {'status' => 'metadata_mismatch', 'expected_sha256' => expected,
            'actual_sha256' => @snapshot_sha256, 'errors' => metadata_errors,
            'reason' => 'snapshot hash matches but query metadata does not'}
        end
        {'status' => 'verified', 'sha256' => @snapshot_sha256,
          'basis' => @snapshot_digest_binding['basis'], 'reason' => 'query provenance and snapshot metadata match'}
      end

      def snapshot_metadata_errors
        expected = @report['snapshot']
        return ['query snapshot summary is missing'] unless expected.is_a?(Hash)
        errors = []
        records = @snapshot['ireps']
        classes = @snapshot['classes']
        methods = @snapshot['methods'] || {}
        core_methods = @snapshot['core_methods'] || {}
        native_aliases = @snapshot['method_native_aliases']
        fixed_definitions = @snapshot['core_fixed_definitions']
        objects = @snapshot['objects']
        errors << 'snapshot IREP table is malformed' unless records.is_a?(Array)
        errors << 'snapshot class table is malformed' unless classes.is_a?(Hash)
        errors << 'snapshot method tables are malformed' unless methods.is_a?(Hash) && core_methods.is_a?(Hash)
        errors << 'snapshot native alias table is malformed' unless native_aliases.is_a?(Hash)
        errors << 'snapshot core fixed definitions are malformed' unless fixed_definitions.is_a?(Hash)
        errors << 'snapshot object table is malformed' unless objects.is_a?(Array)
        return errors unless records.is_a?(Array) && classes.is_a?(Hash) && methods.is_a?(Hash) &&
          core_methods.is_a?(Hash) && native_aliases.is_a?(Hash) && fixed_definitions.is_a?(Hash) && objects.is_a?(Array)
        errors << 'IREP count differs' unless expected['ireps'] == records.length
        ids = records.filter_map { |record| record['id'] if record.is_a?(Hash) && record['id'].is_a?(Integer) }
        errors << 'IREP IDs are not unique' unless ids.uniq.length == ids.length
        errors << 'class count differs' unless expected['classes'] == classes.length
        errors << 'snapshot contains malformed class rows' unless classes.values.all? { |row| row.is_a?(Hash) }
        mapping_count = (methods.keys | core_methods.keys).length
        errors << 'method mapping count differs' unless expected['method_mappings'] == mapping_count
        entry = expected['entry_irep']
        errors << 'entry IREP is absent from snapshot' unless entry.is_a?(Integer) && records.any? { |record| record.is_a?(Hash) && record['id'] == entry }
        records.each_with_index do |record, record_index|
          unless record.is_a?(Hash) && record['id'].is_a?(Integer) && record['id'] >= 0
            errors << "IREP #{record_index} record or ID is malformed"
            next
          end
          instructions = record['instructions']
          unless instructions.is_a?(Array)
            errors << "IREP #{record_index} instruction table is malformed"
            next
          end
          pcs = []
          instructions.each_with_index do |instruction, instruction_index|
            unless instruction.is_a?(Hash) && instruction['pc'].is_a?(Integer) && instruction['pc'] >= 0
              errors << "IREP #{record_index} instruction #{instruction_index} PC is malformed"
              next
            end
            pcs << instruction['pc']
          end
          errors << "IREP #{record_index} instruction PCs are not unique" unless pcs.uniq.length == pcs.length
        end
        errors
      end

      def bind_query_source
        query_sha = @report.dig('diagnostic_provenance', 'query_sha256')
        unless normalize_sha(query_sha)
          return {'status' => 'unbound', 'reason' => 'query report has no valid query source digest'}
        end
        path = 'source-loader/demand_receiver_query.rb'
        bytes, error = read_bound_file(path)
        unless bytes
          return {'status' => 'unavailable', 'path' => path, 'reason' => error}
        end
        actual = Digest::SHA256.hexdigest(bytes)
        unless actual == query_sha.downcase
          return {'status' => 'digest_mismatch', 'path' => path, 'expected_sha256' => query_sha,
            'actual_sha256' => actual, 'reason' => 'query provenance does not match the checked-out query source'}
        end
        {'status' => 'verified', 'path' => path, 'sha256' => actual}
      end

      def index_sites
        rows = @report['sites']
        unless rows.is_a?(Array)
          @evidence_gaps << {'kind' => 'malformed_sites', 'pointer' => '/sites', 'reason' => 'query report sites is not an array'}
          return
        end
        rows.each_with_index do |site, index|
          pointer = "/sites/#{index}"
          unless site.is_a?(Hash) && site['irep'].is_a?(Integer) && site['irep'] >= 0 &&
              site['pc'].is_a?(Integer) && site['pc'] >= 0
            @evidence_gaps << {'kind' => 'malformed_site', 'pointer' => pointer, 'reason' => 'site has no structured IREP/PC'}
            next
          end
          row = {'site' => site, 'pointer' => pointer, 'index' => index}
          @site_rows << row
          @site_by_location[[site['irep'], site['pc']]] << row
        end
        if @report['sites_truncated'] == true
          @evidence_gaps << {'kind' => 'truncated_sites', 'pointer' => '/sites',
            'reason' => 'the serialized site list omits some query sites'}
        elsif @report['sites_truncated'] != false
          @evidence_gaps << {'kind' => 'site_truncation_unknown', 'pointer' => '/sites_truncated',
            'reason' => 'query report does not state whether sites were truncated'}
        end
      end

      def index_instructions
        records = @snapshot.fetch('ireps', [])
        records.each_with_index do |record, record_index|
          next unless record.is_a?(Hash) && record['id'].is_a?(Integer) && record['instructions'].is_a?(Array)
          record['instructions'].each_with_index do |instruction, instruction_index|
            next unless instruction.is_a?(Hash) && instruction['pc'].is_a?(Integer)
            key = [record['id'], instruction['pc']]
            @instruction_index[key] ||= []
            @instruction_index[key] << {'instruction' => instruction,
              'pointer' => "/ireps/#{record_index}/instructions/#{instruction_index}"}
          end
        end
      end

      def collect_top_level_unknowns
        rows = @report['unknowns']
        unless rows.is_a?(Array)
          @evidence_gaps << {'kind' => 'malformed_unknown_ledger', 'pointer' => '/unknowns',
            'reason' => 'query report unknowns is not an array'}
          return
        end
        rows.each_with_index do |raw, index|
          add_obligation('top_level_unknown', "/unknowns/#{index}", raw,
            location_text: raw.is_a?(Hash) ? [raw['at'], raw['reason']].compact.join(' ') : nil)
        end
      end

      def collect_sites
        @site_rows.each do |row|
          site = row['site']
          pointer = row['pointer']
          %w[receiver_unknowns dispatch_unknowns result_unknowns].each do |field|
            collect_array(site[field], "#{pointer}/#{field}", "site_#{field.delete_suffix('_unknowns')}_unknown", row)
          end
          %w[partial_dispatch_alternative partial_abrupt_alternative].each do |field|
            value = site[field]
            next if value.nil?
            if value.is_a?(Hash) && (value['family'] == 'UNKNOWN' || value['status'] == 'unknown')
              add_obligation("site_#{field}_status", "#{pointer}/#{field}", value,
                location: [site['irep'], site['pc']], site_row: row)
            end
            collect_nested_unknowns(value, "#{pointer}/#{field}", "site_#{field}_unknown", row,
              skip_unknown_family: value.is_a?(Hash) && (value['family'] == 'UNKNOWN' || value['status'] == 'unknown'))
          end
          if site['outcome_summary_status'] == 'unknown' ||
              (site['outcome_summary'].is_a?(Hash) && site['outcome_summary']['family'] == 'UNKNOWN')
            add_obligation('site_outcome_summary_status', "#{pointer}/outcome_summary",
              site['outcome_summary'] || site['outcome_summary_status'],
              location: [site['irep'], site['pc']], location_confidence: 'structured_site_location', site_row: row)
          end
          %w[world_in world_out world_effect normal_return_projection result_values outcome_summary block_fact heap_out].each do |field|
            value = site[field]
            next if value.nil?
            summary_unknown = field == 'outcome_summary' && value.is_a?(Hash) &&
              (value['family'] == 'UNKNOWN' || value['status'] == 'unknown')
            collect_nested_unknowns(value, "#{pointer}/#{field}", "site_#{field}_unknown", row,
              skip_unknown_family: summary_unknown)
          end
        end
      end

      def collect_control_outcomes
        rows = @report['control_outcomes']
        return if rows.nil?
        unless rows.is_a?(Array)
          @evidence_gaps << {'kind' => 'malformed_control_outcomes', 'pointer' => '/control_outcomes',
            'reason' => 'control_outcomes is not an array'}
          return
        end
        rows.each_with_index do |outcome, index|
          pointer = "/control_outcomes/#{index}"
          next unless outcome.is_a?(Hash)
          location = structured_control_location(outcome['context'])
          if outcome['kind'] == 'UNKNOWN_CONTROL' || outcome['family'] == 'UNKNOWN' || outcome.dig('target', 'status') == 'unknown'
            add_obligation('control_outcome_unknown', pointer, outcome, location: location,
              location_confidence: location ? 'structured_control_context' : nil)
          end
          collect_nested_unknowns(outcome, pointer, 'control_outcome_fact_unknown', nil,
            skip_unknown_family: true)
        end
      end

      def collect_rescue_checks
        rows = @report['rescue_checks']
        return if rows.nil?
        unless rows.is_a?(Array)
          @evidence_gaps << {'kind' => 'malformed_rescue_checks', 'pointer' => '/rescue_checks',
            'reason' => 'rescue_checks is not an array'}
          return
        end
        rows.each_with_index do |check, index|
          pointer = "/rescue_checks/#{index}"
          unless check.is_a?(Hash) && check['irep'].is_a?(Integer) && check['pc'].is_a?(Integer)
            @evidence_gaps << {'kind' => 'malformed_rescue_check', 'pointer' => pointer,
              'reason' => 'rescue check has no structured IREP/PC context'}
            next
          end
          context_row = {'pointer' => pointer, 'context_kind' => 'rescue_check',
            'site' => {'irep' => check['irep'], 'pc' => check['pc'],
            'method' => check['method'], 'call_context' => check['call_context'],
            'call_context_id' => check['call_context_id']}}
          check.each do |field, value|
            next if %w[irep pc].include?(field)
            collect_nested_unknowns(value, "#{pointer}/#{json_pointer_escape(field)}",
              "rescue_check_#{field}_unknown", context_row)
          end
        end
      end

      def collect_fallback
        fallback = @report['fallback']
        return if fallback.nil? || fallback == ''
        add_obligation('query_fallback', '/fallback', fallback, location_text: fallback,
          fixed_category: 'undecided', fixed_basis: 'fallback is the first query stop reason, not a complete causal ledger',
          next_action: 'Trace the fallback through structured site, instruction and control-outcome records.')
      end

      # Walk remaining report structures (for example rescue_checks) after the
      # purpose-built site/control ledgers. Pointer/raw deduplication prevents
      # double-counting while ensuring unfamiliar Unknown-bearing fields stay
      # visible instead of disappearing from the diagnostic.
      def collect_unindexed_unknown_facts
        collect_nested_unknowns(@report, '', 'report_nested_unknown', nil)
      end

      def collect_array(value, pointer, source_kind, site_row = nil)
        return if value.nil?
        unless value.is_a?(Array)
          add_obligation("#{source_kind}_malformed", pointer, value)
          @evidence_gaps << {'kind' => 'malformed_unknown_array', 'pointer' => pointer,
            'reason' => 'unknown fact field is not an array'}
          return
        end
        value.each_with_index do |raw, index|
          location = site_row && [site_row['site']['irep'], site_row['site']['pc']]
          add_obligation(source_kind, "#{pointer}/#{index}", raw, location: location,
            location_confidence: location ? 'structured_site_location' : nil, site_row: site_row)
        end
      end

      def collect_nested_unknowns(value, pointer, source_kind, site_row, skip_unknown_family: false)
        case value
        when Hash
          if !skip_unknown_family && (value['family'] == 'UNKNOWN' || value['status'] == 'unknown' || value['kind'] == 'UNKNOWN_CONTROL')
            location = site_row && [site_row['site']['irep'], site_row['site']['pc']]
            add_obligation("#{source_kind}_status", pointer, value, location: location,
              location_confidence: location ? 'structured_site_location' : nil, site_row: site_row)
          end
          if value['unknowns'].is_a?(Array)
            value['unknowns'].each_with_index do |raw, index|
              confidence = site_row && site_row['context_kind'] == 'rescue_check' ?
                'structured_rescue_check_context' : (site_row ? 'structured_site_location' : nil)
              add_obligation(source_kind, "#{pointer}/unknowns/#{index}", raw,
                location: site_row && [site_row['site']['irep'], site_row['site']['pc']],
                location_confidence: confidence, site_row: site_row)
            end
          elsif value.key?('unknowns') && !value['unknowns'].nil?
            add_obligation("#{source_kind}_malformed", "#{pointer}/unknowns", value['unknowns'], site_row: site_row)
          end
          if value['unknown'] == true
            raw = {'unknown' => true}
            raw['reason'] = value['reason'] if value.key?('reason')
            add_obligation("#{source_kind}_heap_marker", pointer, raw,
              location: site_row && [site_row['site']['irep'], site_row['site']['pc']], site_row: site_row)
          end
          value.each do |key, child|
            next if key == 'unknowns'
            next if key == 'unknown' && child == true
            next if skip_unknown_family && key == 'family'
            collect_nested_unknowns(child, "#{pointer}/#{json_pointer_escape(key)}", source_kind,
              site_row, skip_unknown_family: false)
          end
        when Array
          value.each_with_index do |child, index|
            collect_nested_unknowns(child, "#{pointer}/#{index}", source_kind, site_row,
              skip_unknown_family: false)
          end
        end
      end

      def json_pointer_escape(value)
        value.to_s.gsub('~', '~0').gsub('/', '~1')
      end

      def structured_control_location(context)
        return nil unless context.is_a?(Array) && context.length >= 2 && context[0].is_a?(Integer) && context[1].is_a?(Integer)
        [context[0], context[1]]
      end

      def add_obligation(source_kind, pointer, raw, location: nil, location_confidence: nil,
        site_row: nil, location_text: nil, fixed_category: nil, fixed_basis: nil, next_action: nil)
        key = [pointer, canonical(raw)]
        return if @obligation_keys.key?(key)
        @obligation_keys[key] = true
        inferred = location || parse_location(location_text || raw_location_text(raw))
        matches = inferred ? @site_by_location.fetch(inferred, []) : []
        matched_site = site_row || (matches.one? ? matches.first : nil)
        confidence = if location
          location_confidence || 'structured_report_location'
        elsif inferred
          matches.one? ? 'inferred_text_with_unique_site_match' : 'inferred_text_only'
        end
        context = {
          'irep' => location&.first || inferred&.first,
          'pc' => location&.last || inferred&.last,
          'location_confidence' => confidence
        }
        embedded_location = parse_location(location_text || raw_location_text(raw))
        if embedded_location
          context['embedded_text_location'] = {'irep' => embedded_location[0], 'pc' => embedded_location[1],
            'confidence' => 'inferred_from_free_text'}
        end
        if matched_site
          site = matched_site['site']
          if matched_site['context_kind'] == 'rescue_check'
            context['structured_context_kind'] = 'rescue_check'
            context['rescue_check_pointer'] = matched_site['pointer']
          else
            context['site_pointer'] = matched_site['pointer']
            context['call_context_id'] = site['call_context_id'] if site['call_context_id']
            context['call_context'] = site['call_context'] if site['call_context']
            context['site_method'] = site['method'] if site['method']
          end
        elsif inferred && matches.length > 1
          context['ambiguous_site_pointers'] = matches.map { |row| row['pointer'] }
        end
        identity = [@report.dig('diagnostic_provenance', 'query_sha256'), @report['input_profile'], pointer, canonical(raw)]
        id = 'unknown-' + Digest::SHA256.hexdigest(JSON.generate(identity))[0, 20]
        @obligations << {
          'id' => id, 'source_kind' => source_kind, 'source_pointer' => pointer,
          'raw_unknown' => deep_copy(raw), 'source_context' => context,
          'actions' => [], 'primary_category' => nil,
          '_fixed_category' => fixed_category, '_fixed_basis' => fixed_basis,
          '_fixed_next_action' => next_action
        }
      end

      def raw_location_text(raw)
        raw.is_a?(Hash) ? [raw['at'], raw['reason']].compact.join(' ') : raw.to_s
      end

      def parse_location(text)
        match = REPORT_LOCATION.match(text.to_s)
        [match[1].to_i, match[2].to_i] if match
      end

      def instruction_at(location)
        return nil unless @snapshot_verified && location
        rows = @instruction_index[location]
        return nil unless rows && rows.one?
        rows.first.merge('instruction_location' => location)
      end

      def core_operation_at(location, site_row)
        instruction_row = instruction_at(location)
        return nil unless instruction_row
        instruction = instruction_row['instruction']
        name = instruction['core_operation']
        return nil unless name.is_a?(String)
        entry = CoreOperations::CATALOG[name]
        return nil unless entry && SEND_OPS.include?(instruction['op'])
        args = instruction['args']
        record_rows = @snapshot['ireps'].select { |record| record['id'] == location[0] }
        return nil unless record_rows.one?
        record = record_rows.first
        symbols = record['symbols']
        expected_arg_length = instruction['op'].end_with?('0') ? 2 : 3
        return nil unless args.is_a?(Array) && args.length == expected_arg_length && symbols.is_a?(Array)
        return nil unless record['nregs'].is_a?(Integer) && record['nregs'].positive?
        return nil unless args[0].is_a?(Integer) && args[0] >= 0 && args[0] < record['nregs']
        return nil unless args[1].is_a?(Integer) && args[1] >= 0 && args[1] < symbols.length
        argc = instruction['op'].end_with?('0') ? 0 : args[2]
        return nil unless argc.is_a?(Integer) && argc >= 0 && args[0] + argc < record['nregs']
        selector = symbols[args[1]]
        return nil unless selector == entry[1] && argc == entry[2]
        return nil if site_row && site_row['site']['method'] && site_row['site']['method'] != selector
        {'instruction' => instruction, 'instruction_pointer' => instruction_row['pointer'],
          'operation' => name, 'catalog' => {'owner' => entry[0], 'selector' => entry[1],
            'arity' => entry[2], 'effect' => entry[3], 'callbacks' => entry[4]}}
      end

      def core_fixed_at(location, site_row)
        instruction_row = instruction_at(location)
        return nil unless instruction_row
        instruction = instruction_row['instruction']
        return nil unless SEND_OPS.include?(instruction['op'])
        target = instruction['core_fixed']
        return nil unless target.is_a?(Hash) && target.keys.sort == %w[id name owner]
        return nil unless target['id'].is_a?(Integer) && target['id'] >= 0 &&
          target['owner'].is_a?(String) && target['name'].is_a?(String) &&
          /\A__core_[a-zA-Z0-9_]+\z/.match?(target['name'])
        definitions = @snapshot.fetch('core_fixed_definitions', {})
        definition = definitions[target['name']]
        return nil unless definition == target && @snapshot.fetch('classes', {}).key?(target['owner'])
        record = @snapshot['ireps'].find { |candidate| candidate['id'] == location[0] }
        return nil unless record && record['symbols'].is_a?(Array) && instruction['args'].is_a?(Array)
        args = instruction['args']
        expected_arg_length = instruction['op'].end_with?('0') ? 2 : 3
        return nil unless args.length == expected_arg_length && record['nregs'].is_a?(Integer) && record['nregs'].positive?
        return nil unless args[0].is_a?(Integer) && args[0] >= 0 && args[0] < record['nregs']
        return nil unless args[1].is_a?(Integer) && args[1] >= 0 && args[1] < record['symbols'].length
        argc = instruction['op'].end_with?('0') ? 0 : args[2]
        return nil unless argc.is_a?(Integer) && argc >= 0 && args[0] + argc < record['nregs']
        target_rows = @snapshot['ireps'].select { |candidate| candidate['id'] == target['id'] }
        return nil unless target_rows.one?
        selector = record['symbols'][args[1]]
        return nil unless selector == target['name']
        return nil if site_row && site_row['site']['method'] && site_row['site']['method'] != selector
        {'instruction' => instruction, 'instruction_pointer' => instruction_row['pointer'],
          'target' => target, 'definition_pointer' => '/core_fixed_definitions/' + json_pointer_escape(target['name'])}
      end

      def explicit_native_owner_at(site_row)
        return nil unless @snapshot_verified && site_row
        site = site_row['site']
        selector = site['method']
        values = site['receiver_values']
        return nil unless selector.is_a?(String) && values.is_a?(Array) && !values.empty?
        owners = values.filter_map { |value| value['class'] if value.is_a?(Hash) && value['class'].is_a?(String) }.uniq
        return nil unless owners.one?
        owner = owners.first
        row = @snapshot.fetch('classes', {})[owner]
        return nil unless row.is_a?(Hash) && Array(row['native_methods']).include?(selector)

        key = owner + '#' + selector
        blockers = []
        blockers << 'receiver is nominal or symbolic, not a concrete instance' if values.any? { |value| nominal_receiver?(value) }
        blockers << 'receiver class is ambiguous or some receiver values omit a class' if values.any? { |value| !value.is_a?(Hash) || value['class'] != owner }
        blockers << 'receiver kind is not a concrete instance' if values.any? { |value| value['kind'] != 'instance' }
        blockers << 'receiver or dispatch facts are unknown' unless site['receiver_unknowns'] == [] && site['dispatch_unknowns'] == []
        blockers << 'input world is missing or unknown' unless known_snapshot_world?(site['world_in'])
        blockers << 'a prepend entry may win method lookup' if prepend_entries(row).any?
        blockers << 'class declaration undefines the selector' if Array(row['undefined_methods']).include?(selector)
        blockers << 'class metadata records removal of this native selector' if Array(row['removed_native_methods']).include?(selector)
        blockers << 'a saved method or core method binding conflicts with the native declaration' if
          (@snapshot['methods'] || {}).key?(key) || (@snapshot['core_methods'] || {}).key?(key)
        blockers << 'native alias metadata conflicts with the direct declaration' if native_alias_for?(owner, selector)
        values.each do |value|
          next unless value.is_a?(Hash)
          if value['object_id'].is_a?(Integer)
            objects = Array(@snapshot['objects']).select do |candidate|
              candidate.is_a?(Hash) && candidate['id'] == value['object_id']
            end
            if objects.length != 1
              blockers << 'receiver object is missing or ambiguous in the snapshot, so singleton overrides are unverified'
            elsif objects.first['singleton_class']
              blockers << 'receiver object has a singleton class that may override the selector'
            end
          else
            blockers << 'receiver object identity is absent, so singleton overrides are unverified'
          end
        end
        {
          'owner' => owner, 'selector' => selector,
          'class_pointer' => '/classes/' + json_pointer_escape(owner) + '/native_methods',
          'declared_native' => true, 'selected' => blockers.empty?, 'selection_blockers' => blockers.uniq
        }
      end

      def nominal_receiver?(value)
        return false unless value.is_a?(Hash)
        return true if value['nominal'] == true || value['nominal_receiver'] == true || value['kind'] == 'nominal'
        value.any? do |key, child|
          (key.to_s.match?(/nominal/i) && child != false && !child.nil?) ||
            (child.is_a?(Hash) && nominal_receiver?(child)) ||
            (child.is_a?(Array) && child.any? { |item| nominal_receiver?(item) })
        end
      end

      def known_snapshot_world?(world)
        world.is_a?(Hash) && world['unknowns'] == [] && world['values'].is_a?(Array) &&
          world['values'].length == 1 && world['values'][0].is_a?(Hash) && world['values'][0]['world'] == 'snapshot'
      end

      def prepend_entries(row)
        %w[prepends prepend_modules prepended_modules].flat_map do |key|
          Array(row[key]).reject { |value| value.nil? || value == false }
        end
      end

      def native_alias_for?(owner, selector)
        aliases = @snapshot['method_native_aliases'] || {}
        return true unless aliases.is_a?(Hash)
        return true if aliases.key?(owner + '#' + selector)
        aliases.values.any? do |value|
          value.is_a?(Hash) && value['owner'] == owner && value['name'] == selector
        end
      end

      def audit_native_candidates
        return [] unless @snapshot_verified
        audit_array_empty_candidate
      end

      def audit_array_empty_candidate
        owner = 'Array'
        selector = 'empty?'
        target_name = '__core_ruby_array_empty'
        id = @snapshot.fetch('core_methods', {})[owner + '#' + selector]
        fixed = @snapshot.fetch('core_fixed_definitions', {})[target_name]
        return [] unless id.is_a?(Integer) && fixed == {'id' => id, 'owner' => owner, 'name' => target_name}
        return [] unless @snapshot.fetch('methods', {})[owner + '#' + selector] == id
        return [] if native_alias_for?(owner, selector)
        array_row = @snapshot.fetch('classes', {})[owner]
        return [] unless array_row.is_a?(Hash) && !Array(array_row['undefined_methods']).include?(selector)
        records = @snapshot.fetch('ireps', []).each_with_index.select do |record, _index|
          record.is_a?(Hash) && record['id'] == id
        end
        return [] unless records.one?
        record, record_index = records.first
        shape = array_empty_shape(record)
        return [] unless shape
        location_associated = @obligations.count do |obligation|
          obligation.dig('source_context', 'irep') == id
        end
        [{
          'candidate_id' => 'array-empty-direct-storage-v1',
          'category' => 'native_implementation',
          'status' => 'structurally_verified_candidate',
          'observed_unknown_occurrences' => location_associated,
          'location_associated_unknown_occurrences' => location_associated,
          'causally_linked_unknown_occurrences' => 0,
          'obligation_linkage' => 'location association only; causal linkage is unproved; candidate is separate from Unknown actions',
          'method_binding' => {'owner' => owner, 'selector' => selector, 'irep' => id,
            'core_method_pointer' => '/core_methods/Array#empty?',
            'fixed_definition_pointer' => '/core_fixed_definitions/' + target_name},
          'instruction_pointer' => "/ireps/#{record_index}/instructions",
          'verified_shape' => shape,
          'audit_basis' => 'exact saved Array#empty? core/fixed binding and reviewed five-op length/zero/equality body; no selector-name-only inference',
          'implementation_status' => 'not_assessed',
          'next_action' => 'Review a direct array-storage predicate against CRuby parity and override/callback boundaries before proposing runtime changes.',
          'retention_authorized' => false, 'removal_authorized' => false
        }]
      end

      def array_empty_shape(record)
        code = record['instructions']
        return nil unless code.is_a?(Array) && code.length == 5 && Array(record['catch_handlers']).empty?
        pcs = code.map { |instruction| instruction.is_a?(Hash) ? instruction['pc'] : nil }
        return nil unless pcs.all? { |pc| pc.is_a?(Integer) && pc >= 0 } && pcs.uniq.length == pcs.length
        enter, length, zero, equality, finish = code
        return nil unless enter.is_a?(Hash) && enter['op'] == 'ENTER' && enter['args'] == [0]
        return nil unless length.is_a?(Hash) && length['op'] == 'SSEND0' && length['core_operation'] == '__core_array_length'
        args = length['args']
        return nil unless args.is_a?(Array) && args.length == 2 && args.all? { |arg| arg.is_a?(Integer) && arg >= 0 }
        symbols = record['symbols']
        return nil unless symbols.is_a?(Array) && args[1] < symbols.length && symbols[args[1]] == 'length'
        length_operation = CoreOperations::CATALOG['__core_array_length']
        return nil unless length_operation == ['Array', 'length', 0, 'read', []]
        length_register = args[0]
        return nil unless length_register.is_a?(Integer) && length_register >= 0
        return nil unless zero.is_a?(Hash) && zero['op'] == 'LOADI_0' && zero['args'] == [length_register + 1]
        return nil unless equality.is_a?(Hash) && equality['op'] == 'EQ' && equality['args'] == [length_register]
        return nil unless finish.is_a?(Hash) && finish['op'] == 'RETURN' && finish['args'] == [length_register]
        nregs = record['nregs']
        return nil unless nregs.is_a?(Integer) && nregs > length_register + 1
        {'ops' => code.map { |instruction| instruction['op'] },
          'length_register' => length_register, 'zero_register' => length_register + 1,
          'zero_literal' => 0, 'core_operation' => '__core_array_length',
          'core_operation_catalog' => {'owner' => length_operation[0], 'selector' => length_operation[1],
            'arity' => length_operation[2], 'effect' => length_operation[3], 'callbacks' => length_operation[4]}}
      end

      def bind_runtime_evidence
        return {'status' => 'absent', 'reason' => 'no separately bound runtime evidence was supplied'} unless @runtime_evidence
        unless @runtime_evidence.is_a?(Hash) && @runtime_evidence['schema'] == RUNTIME_EVIDENCE_SCHEMA
          return runtime_gap('runtime evidence schema is missing or unsupported')
        end
        unless %w[verified verified_assertion computed_from_object].include?(@report_digest_binding['status'])
          return runtime_gap('input report digest is not bound to its bytes or deterministic serialization')
        end
        unless @runtime_evidence['report_sha256'] == @report_sha256
          return runtime_gap('runtime evidence report hash does not match the input report')
        end
        query_sha = @report.dig('diagnostic_provenance', 'query_sha256')
        unless normalize_sha(query_sha) && @runtime_evidence['query_sha256'] == query_sha
          return runtime_gap('runtime evidence query hash does not match report provenance')
        end
        unless @snapshot_verified && @runtime_evidence['snapshot_sha256'] == @snapshot_sha256
          return runtime_gap('runtime evidence snapshot hash is absent, mismatched, or unverified')
        end
        records = @runtime_evidence['runtime_records']
        return runtime_gap('runtime_records is not an array') unless records.is_a?(Array)
        validated = []
        errors = []
        records.each_with_index do |record, index|
          row, error = validate_runtime_record(record, index)
          row ? validated << row : errors << error
        end
        @validated_runtime_records = validated
        if errors.any?
          errors.each { |error| @evidence_gaps << error }
          {'status' => validated.empty? ? 'rejected' : 'partially_verified',
            'verified_records' => validated.length, 'rejected_records' => errors.length,
            'errors' => errors}
        else
          {'status' => 'verified', 'verified_records' => validated.length, 'rejected_records' => 0}
        end
      end

      def runtime_gap(reason)
        gap = {'kind' => 'runtime_evidence_unbound', 'pointer' => '/runtime_evidence', 'reason' => reason}
        @evidence_gaps << gap
        {'status' => 'rejected', 'verified_records' => 0, 'rejected_records' => 0, 'reason' => reason}
      end

      def validate_runtime_record(record, index)
        pointer = "/runtime_records/#{index}"
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer, 'reason' => 'record is not an object'}] unless record.is_a?(Hash)
        operation = record['operation']
        unless record['status'] == 'known_limitation' && record['scope'] == 'operation_known_limitation' &&
            record['comparison'] == 'KNOWN_LIMITATION' && record['reviewed'] == true &&
            record['applies_to_this_call_inputs'] == false && operation.is_a?(Hash) &&
            operation['core_operation'].is_a?(String) && record['evidence_file'].is_a?(String) &&
            record['evidence_record_pointer'].is_a?(String) && record['fixture_source_file'].is_a?(String) &&
            record['cruby_observed'] && record['wasm_observed'] &&
            record['implementation_source_hashes'].is_a?(Hash) && !record['implementation_source_hashes'].empty?
          return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer, 'reason' => 'record lacks exact operation, scope, reviewed parity, or file bindings'}]
        end
        digest_fields = %w[evidence_file_sha256 fixture_source_sha256]
        digest_fields.each do |field|
          return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/' + field, 'reason' => 'required SHA-256 field is malformed'}] unless normalize_sha(record[field])
        end
        record['implementation_source_hashes'].each do |path, digest|
          return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/implementation_source_hashes', 'reason' => 'source hash is malformed'}] unless path.is_a?(String) && normalize_sha(digest)
        end
        evidence_bytes, error = read_bound_file(record['evidence_file'])
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/evidence_file', 'reason' => error}] unless evidence_bytes
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/evidence_file_sha256', 'reason' => 'evidence file hash differs'}] unless Digest::SHA256.hexdigest(evidence_bytes) == record['evidence_file_sha256']
        evidence = JSON.parse(evidence_bytes)
        evidence_row = json_pointer_get(evidence, record['evidence_record_pointer'])
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/evidence_record_pointer', 'reason' => 'evidence pointer does not resolve to a row'}] unless evidence_row.is_a?(Hash)
        fields = {'comparison' => 'comparison', 'cruby' => 'cruby_observed', 'wasm' => 'wasm_observed'}
        fields.each do |evidence_field, manifest_field|
          unless canonical(evidence_row[evidence_field]) == canonical(record[manifest_field])
            return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer,
              'reason' => "evidence row #{evidence_field} does not match manifest"}]
          end
        end
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/fixture_source_sha256', 'reason' => 'fixture digest differs from evidence record'}] unless evidence_row['source_sha256'] == record['fixture_source_sha256']
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer, 'reason' => 'parity outcomes are equal, not a demonstrated runtime limitation'}] if canonical(evidence_row['cruby']) == canonical(evidence_row['wasm'])
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer, 'reason' => 'parity row does not explicitly preserve deletion authority'}] unless evidence_row['deletion_authorized'] == false
        fixture_bytes, fixture_error = read_bound_file(record['fixture_source_file'])
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/fixture_source_file', 'reason' => fixture_error}] unless fixture_bytes
        return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/fixture_source_sha256', 'reason' => 'fixture source hash differs'}] unless Digest::SHA256.hexdigest(fixture_bytes) == record['fixture_source_sha256']
        record['implementation_source_hashes'].each do |path, expected_digest|
          bytes, file_error = read_bound_file(path)
          return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/implementation_source_hashes/' + json_pointer_escape(path), 'reason' => file_error}] unless bytes
          return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/implementation_source_hashes/' + json_pointer_escape(path), 'reason' => 'implementation source hash differs'}] unless Digest::SHA256.hexdigest(bytes) == expected_digest
        end
        query_source = 'source-loader/demand_receiver_query.rb'
        unless record['implementation_source_hashes'][query_source] == @report.dig('diagnostic_provenance', 'query_sha256')
          return [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/implementation_source_hashes',
            'reason' => 'query implementation hash does not match report provenance'}]
        end
        [record.merge('_manifest_pointer' => pointer, '_evidence_pointer' => record['evidence_record_pointer']), nil]
      rescue JSON::ParserError => error
        [nil, {'kind' => 'runtime_record_rejected', 'pointer' => pointer + '/evidence_file', 'reason' => "evidence JSON is malformed: #{error.message}"}]
      end

      def read_bound_file(path)
        return [nil, 'path must be repository-relative'] unless path.is_a?(String) && !path.empty? &&
          !Pathname.new(path).absolute? && !path.include?("\0") && !path.match?(/\A[A-Za-z]:[\\\/]/)
        components = path.tr('\\', '/').split('/')
        return [nil, 'path must not contain traversal components'] if components.include?('..') || components.include?('.')
        candidate = File.expand_path(path, @project_root)
        root_prefix = @project_root.end_with?(File::SEPARATOR) ? @project_root : @project_root + File::SEPARATOR
        return [nil, 'path escapes project root'] unless candidate.start_with?(root_prefix)
        real = File.realpath(candidate)
        return [nil, 'resolved file escapes project root'] unless real.start_with?(root_prefix)
        [File.binread(real), nil]
      rescue SystemCallError => error
        [nil, "file cannot be read: #{error.message}"]
      end

      def json_pointer_get(value, pointer)
        return value if pointer == ''
        return nil unless pointer.start_with?('/') && !pointer.match?(/~(?![01])/)
        pointer.split('/').drop(1).reduce(value) do |current, token|
          token = token.gsub('~1', '/').gsub('~0', '~')
          case current
          when Hash then current[token]
          when Array
            next nil unless /\A(?:0|[1-9][0-9]*)\z/.match?(token)
            (Integer(token, 10) rescue nil).then { |index| index && current[index] }
          else nil
          end
        end
      end

      def classify(obligation, candidates)
        location = [obligation.dig('source_context', 'irep'), obligation.dig('source_context', 'pc')]
        location = nil unless location.all? { |item| item.is_a?(Integer) }
        site_rows = location ? @site_by_location.fetch(location, []) : []
        site_row = site_rows.one? ? site_rows.first : nil
        actions = []
        core = core_operation_at(location, site_row)
        if core && native_contract_obligation?(obligation, site_row)
          actions << action('native_contract_audit', 'exact_structural',
            'Snapshot opcode, compiler-authored core_operation annotation, selector/arity, and CoreOperations catalog agree.',
            ['/ireps instruction core_operation annotation', core['instruction_pointer'], '/lib/core_operations.rb CoreOperations::CATALOG'],
            ['The operation-level host, callback, exception, and effect contract must be closed independently.'],
            'Audit the native operation contract and its Ruby/host exception edges.', cause_proven: false,
            metadata: {'native_operation' => core['operation'], 'catalog' => core['catalog']})
        elsif (native = explicit_native_owner_at(site_row)) && native_contract_obligation?(obligation, site_row)
          confidence = native['selected'] ? 'exact_structural' : 'declaration_only'
          basis = native['selected'] ?
            'Concrete receiver, known world, direct native declaration, and available selection barriers agree for this site.' :
            'Snapshot class metadata declares this selector native, but dispatch selection is not proven.'
          actions << action('native_contract_audit', confidence, basis,
            [site_row['pointer'] + '/receiver_values', native['class_pointer'], site_row['pointer'] + '/world_in'],
            native['selected'] ?
              ['The operation-level host, callback, exception, and effect contract must be closed independently.'] :
              native['selection_blockers'].map { |item| item + '.' },
            native['selected'] ?
              'Audit the native method contract, including callback and exception behavior.' :
              'Prove method selection against receiver, prepend, alias, undef, world, and singleton boundaries before auditing its contract.',
            cause_proven: false,
            metadata: {'native_owner' => native['owner'], 'selector' => native['selector'],
              'native_declaration_selected' => native['selected'],
              'selection_blockers' => native['selection_blockers']})
        end

        if runtime_action = runtime_action_for(obligation, location, site_row)
          actions << runtime_action
        end

        if analysis_gap?(obligation, site_row)
          actions << action('analysis_improvement', location ? 'structured_or_inferred' : 'structured_report',
            'The Unknown is carried by receiver, dispatch, CFG/control, value, world, or heap facts in the analyzer report.',
            evidence_pointers(obligation, site_row),
            ['A causal path from this occurrence to the earliest widening point is not recorded in query output.'],
            'Trace receiver/dispatch/CFG/value/heap facts to the earliest supported analysis frontier.', cause_proven: false)
        end
        if actions.empty?
          if obligation['_fixed_category'] == 'undecided'
            actions << action('undecided', 'insufficient_evidence', obligation['_fixed_basis'],
              evidence_pointers(obligation, site_row), missing_proof_for(obligation, site_row),
              obligation['_fixed_next_action'], cause_proven: false)
          else
            actions << action('undecided', 'insufficient_evidence',
              'The report does not provide enough structured evidence to distinguish an analysis gap from runtime semantics.',
              evidence_pointers(obligation, site_row),
              missing_proof_for(obligation, site_row),
              'Provide a hash-bound normalized snapshot and inspect the exact instruction and selected runtime path.', cause_proven: false)
          end
        end
        obligation['actions'] = actions
        obligation['primary_category'] = primary_category(actions)
        obligation['cause_proven'] = actions.any? { |item| item['cause_proven'] == true }
        %w[_fixed_category _fixed_basis _fixed_next_action].each { |key| obligation.delete(key) }
      end

      # Native annotations establish which implementation may run; they do
      # not make every Unknown carried through that call a native-contract
      # defect. Keep receiver/world/heap widening on the analysis track unless
      # this occurrence is attached to an open result, abrupt, or control
      # obligation of the operation itself.
      def native_contract_obligation?(obligation, site_row)
        return false unless site_row
        source = obligation['source_kind']
        pointer = obligation['source_pointer']
        return true if source == 'site_result_unknown' || source == 'site_result_values_unknown'
        if source.start_with?('site_partial_dispatch_alternative', 'site_partial_abrupt_alternative')
          return false if pointer.match?(%r{/(?:heap|world)(?:/|$)})
          return true
        end
        return true if source == 'control_outcome_unknown'
        if source == 'control_outcome_fact_unknown'
          return true if pointer.include?('/value_types/') || pointer.include?('/effects/')
          return false
        end
        if source.start_with?('site_outcome_summary')
          summary = site_row['site']['outcome_summary']
          if pointer.include?('/value/') || pointer.end_with?('/outcome_summary/unknowns')
            return true
          end
          return true if summary.is_a?(Hash) && summary['closed'] != true &&
            !pointer.match?(%r{/(?:heap|world)(?:/|$)})
        end
        return true if source.start_with?('site_normal_return_projection') &&
          (pointer.include?('/values/unknowns') || pointer.match?(%r{/normal_return_projection/unknowns/}))
        false
      end

      def runtime_action_for(obligation, location, site_row)
        return nil unless @runtime_binding['status'] == 'verified' && location && site_row
        return nil unless native_contract_obligation?(obligation, site_row)
        matches = Array(@validated_runtime_records).filter_map do |record|
          core = core_operation_at(location, site_row)
          next unless core && core['operation'] == record.dig('operation', 'core_operation')
          record
        end
        return nil unless matches.one?
        runtime = matches.first
        action('runtime_compatibility', 'conditional_operation_scope',
          'A separately hash-bound parity record demonstrates a mismatch for this exact annotated operation; the query profile does not prove the same input reaches the failing case.',
          [runtime['_manifest_pointer'], runtime['_evidence_pointer'], core_operation_at(location, site_row)['instruction_pointer']],
          ['The tested parity input is not proven equivalent to this query call input.'],
          'Review the runtime limitation for this operation and verify whether the query call can reach the tested condition.',
          cause_proven: false, scope: 'operation_known_limitation', applies_to_this_call_inputs: false,
          metadata: {'runtime_record_id' => runtime['record_id'], 'comparison' => runtime['comparison']})
      end

      def analysis_gap?(obligation, site_row)
        return true if obligation['source_kind'].start_with?('rescue_check_', 'site_receiver_unknown', 'site_dispatch_unknown',
          'site_result_unknown', 'site_world_', 'site_heap_', 'site_partial_', 'site_outcome_summary_',
          'site_normal_return_projection_', 'site_block_fact_', 'control_outcome')
        raw = obligation['raw_unknown']
        return true if raw.is_a?(Hash) && %w[receiver dispatch_world heap control type].include?(raw['kind']) && site_row
        false
      end

      def action(category, confidence, basis, evidence, missing_proof, next_action,
        cause_proven:, scope: nil, applies_to_this_call_inputs: nil, metadata: {})
        row = {'category' => category, 'confidence' => confidence, 'basis' => basis,
          'evidence_pointers' => evidence.compact.uniq, 'missing_proof' => missing_proof,
          'next_action' => next_action, 'cause_proven' => cause_proven}
        row['scope'] = scope if scope
        row['applies_to_this_call_inputs'] = applies_to_this_call_inputs unless applies_to_this_call_inputs.nil?
        row.merge!(metadata)
        row
      end

      def evidence_pointers(obligation, site_row)
        values = [obligation['source_pointer']]
        values << site_row['pointer'] if site_row
        location = [obligation.dig('source_context', 'irep'), obligation.dig('source_context', 'pc')]
        instruction = instruction_at(location) if location.all? { |item| item.is_a?(Integer) }
        values << instruction['pointer'] if instruction
        values
      end

      def missing_proof_for(obligation, site_row)
        missing = []
        missing << 'A hash-bound normalized snapshot is unavailable.' unless @snapshot_verified
        missing << 'The serialized sites are truncated or truncation status is missing.' if @report['sites_truncated'] != false
        missing << 'No unique structured source site could be associated with this occurrence.' unless site_row
        missing << 'No selected native implementation or saved binding is proven.'
        missing
      end

      def primary_category(actions)
        categories = actions.map { |item| item['category'] }
        return 'native_contract_audit' if categories.include?('native_contract_audit') &&
          actions.any? { |item| item['category'] == 'native_contract_audit' && item['confidence'] == 'exact_structural' }
        return 'runtime_compatibility' if categories.include?('runtime_compatibility') &&
          actions.any? { |item| item['category'] == 'runtime_compatibility' && item['scope'] == 'operation_known_limitation' }
        return 'analysis_improvement' if categories.include?('analysis_improvement')
        return 'native_implementation' if categories.include?('native_implementation') &&
          actions.any? { |item| item['category'] == 'native_implementation' && item['confidence'] == 'reviewed_method_audit' }
        'undecided'
      end

      def metrics_projection
        metrics = @report['metrics'].is_a?(Hash) ? @report['metrics'] : {}
        {
          'raw_query_metrics' => deep_copy(metrics),
          'unknown_sites_semantics' => 'Query metric counts sites whose receiver_unknowns or dispatch_unknowns are non-empty; it is not an Unknown obligation count.',
          'serialized_site_count' => @report['sites'].is_a?(Array) ? @report['sites'].length : nil,
          'site_count_total' => @report['site_count_total'],
          'sites_truncated' => @report['sites_truncated']
        }
      end

      def summary
        category_counts = Hash.new(0)
        action_counts = Hash.new(0)
        source_counts = Hash.new(0)
        @obligations.each do |obligation|
          category_counts[obligation['primary_category']] += 1
          source_counts[obligation['source_kind']] += 1
          obligation['actions'].each { |item| action_counts[item['category']] += 1 }
        end
        {'obligations' => @obligations.length,
          'serialized_unknown_occurrences' => @obligations.count { |item| !%w[query_fallback].include?(item['source_kind']) },
          'fallback_occurrences' => @obligations.count { |item| item['source_kind'] == 'query_fallback' },
          'primary_category_counts' => category_counts.sort.to_h,
          'action_category_counts' => action_counts.sort.to_h,
          'source_kind_counts' => source_counts.sort.to_h,
          'native_candidate_audits' => audit_native_candidates.length}
      end

      def deep_copy(value)
        JSON.parse(JSON.generate(value))
      rescue TypeError
        value
      end
    end
  end
end
