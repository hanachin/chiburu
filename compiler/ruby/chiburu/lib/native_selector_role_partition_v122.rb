# frozen_string_literal: true

require 'digest'
require 'set'
require_relative 'native_values'

module ChiburuPrototype
  # Consumer-side projection of selector roles from a source-bound native
  # audit. It omits a metadata row from body roots only when the exact current
  # WAT function proves that the lookup result is reduced to a boolean guard.
  # This is candidate analysis only; it does not certify producer closure,
  # metadata deletion, or body deletion.
  module NativeSelectorRolePartitionV122
    ROLES = %w[ruby_dispatch metadata_observation].freeze
    RUBY_DISPATCH_CLASSIFICATIONS = %w[finite_selector_superset
      incoming_selector_forwarding producer_dependent_dynamic_edge].freeze
    RETENTION_RULES = %w[retain_selector_in_both_method_maps retain_all_method_mappings
      preserve_lookup_and_method_metadata preserve_all_lookup_and_method_metadata].freeze
    SAFE_LOOKUP_OWNER = '$vm_native_array_enum_supported'.freeze
    FIELDS = %w[site_id owner callee offset classification selector_role
      selector_expression selector_superset_ids selector_superset_names
      source_reason retention_rule].freeze
    FUNCTION_PREFIX = '(func$vm_native_array_enum_supported(param$receiveri64)(param$methodi32)(resulti32)'.freeze
    FUNCTION_SUFFIX = '(i32.const0))'.freeze
    WAT_STRUCTURAL_BYTES = /[()";]/n.freeze
    WAT_STRING_BREAK_BYTES = /["\\]/n.freeze
    LOOKUP_GUARD = /\(if\(i32\.and\(i32\.eq\(local\.get\$method\)\(i32\.const(?<method_index>\d+)\)\)\(i32\.eq\(call\$vm_lookup\(call\$vm_class\(local\.get\$receiver\)\)\(i32\.const(?<symbol_id>\d+)\)\)\(i32\.const\d+\)\)\)\(then\(return\(i32\.const1\)\)\)\)/.freeze

    module_function

    # `report` and `emitted_wat` are read from the actual, current in-process
    # Result only after SelectorExecutionClosure validates its compiler
    # context. This transform alone never mints that binding.
    def partition(report, emitted_wat: nil, emitted_symbol_ids: nil)
      selector_supersets = report.is_a?(Hash) ? report['selector_supersets'] : nil
      finite_names = selector_supersets.is_a?(Hash) ? selector_supersets['finite_names'] : nil
      rows = selector_supersets.is_a?(Hash) ? selector_supersets['per_callsite'] : nil
      obligations = metadata_obligations(rows)

      unless valid_finite_names?(finite_names)
        return fallback(nil, obligations, 'legacy finite selector union is malformed')
      end
      unless rows.is_a?(Array) && rows.all? { |row| valid_row?(row) }
        return fallback(finite_names, obligations,
          'per-callsite role rows are missing, malformed, or have an unknown selector role/classification',
          unclassified_rows: unclassified_rows(rows))
      end

      reconstructed_names = rows.flat_map { |row| Array(row['selector_superset_names']) }.uniq.sort
      unless reconstructed_names == finite_names.uniq.sort
        return fallback(finite_names, obligations,
          'per-callsite role union does not match the audited finite selector union')
      end

      finite_ids = selector_supersets['finite_symbol_ids']
      row_ids = rows.flat_map { |row| Array(row['selector_superset_ids']) }.uniq.sort
      unless finite_ids.is_a?(Array) && finite_ids.all? { |id| id.is_a?(Integer) } &&
          row_ids == finite_ids.uniq.sort
        return fallback(finite_names, obligations,
          'per-callsite role IDs do not match the audited finite symbol ID union')
      end

      ruby_names = rows.select { |row| row['selector_role'] == 'ruby_dispatch' }
        .flat_map { |row| Array(row['selector_superset_names']) }.uniq.sort
      metadata_rows = rows.select { |row| row['selector_role'] == 'metadata_observation' }
      lookup_profile = array_enum_lookup_only_profile(report, emitted_wat,
        emitted_symbol_ids)
      safe_site_ids = safe_array_enum_metadata_site_ids(metadata_rows,
        lookup_profile, emitted_symbol_ids)
      metadata_names = metadata_rows.flat_map do |row|
        Array(row['selector_superset_names'])
      end.uniq.sort
      safe_metadata_names = metadata_names.select do |name|
        matching = metadata_rows.select do |row|
          Array(row['selector_superset_names']).include?(name)
        end
        !matching.empty? && matching.all? { |row| safe_site_ids.include?(row['site_id']) }
      end
      omitted_names = safe_metadata_names - ruby_names
      compatibility_names = metadata_names - safe_metadata_names
      effective_roots = (ruby_names + compatibility_names).uniq.sort

      obligations = obligations.map do |row|
        names = Array(row['selector_superset_names'])
        disposition = if names.any? { |name| ruby_names.include?(name) }
          'ruby_dispatch_root_also_present'
        elsif !names.empty? && names.all? { |name| safe_metadata_names.include?(name) }
          'source_bound_lookup_only_row_omitted_from_body_roots'
        else
          'legacy_compatibility_body_root_retained'
        end
        row.merge('body_root_disposition'=>disposition)
      end

      {
        'status'=>'partitioned_candidate_only',
        'root_names'=>effective_roots,
        'ruby_dispatch_names'=>ruby_names,
        'compatibility_root_names'=>compatibility_names,
        'omitted_lookup_only_names'=>omitted_names,
        'metadata_names'=>metadata_names,
        'metadata_obligations'=>obligations,
        'unclassified_selector_rows'=>[],
        'lookup_only_source_profile'=>lookup_profile,
        'fallback_reason'=>nil,
        'candidate_only'=>true,
        'selection_authorized'=>false,
        'retention_authorized'=>false
      }
    rescue StandardError, SystemStackError
      fallback(nil, [], 'role partition failed closed')
    end

    # Keep the legacy audit-root queue order for selectors independently
    # required by the bound ENUM_METHODS catalog. The role projection remains
    # unchanged; this only restores catalog-backed names at their prior
    # position before producer-family roots are queued.
    def catalog_root_schedule(legacy_names:, projected_root_names:,
                              catalog_roots_bound:, catalog_selectors: NativeValues::ENUM_METHODS)
      unless valid_finite_names?(legacy_names) && valid_finite_names?(projected_root_names)
        return {'scheduled_root_names'=>nil, 'catalog_reintroduced_names'=>[],
          'catalog_reintroduction_reason'=>'legacy or projected finite selector names are malformed',
          'candidate_only'=>true, 'selection_authorized'=>false,
          'retention_authorized'=>false}
      end

      legacy_names = legacy_names.uniq
      projected_root_names = projected_root_names.uniq
      unless (projected_root_names - legacy_names).empty?
        return {'scheduled_root_names'=>nil, 'catalog_reintroduced_names'=>[],
          'catalog_reintroduction_reason'=>'role-projected roots do not fit the legacy finite selector union',
          'candidate_only'=>true, 'selection_authorized'=>false,
          'retention_authorized'=>false}
      end

      projected_set = projected_root_names.to_set
      catalog_names = (valid_finite_names?(catalog_selectors) ? catalog_selectors : NativeValues::ENUM_METHODS).to_set
      reintroduced = if catalog_roots_bound == true
        legacy_names.select do |name|
          catalog_names.include?(name) && !projected_set.include?(name)
        end
      else
        []
      end
      reintroduced_set = reintroduced.to_set
      scheduled = legacy_names.select do |name|
        projected_set.include?(name) || reintroduced_set.include?(name)
      end
      reason = if reintroduced.empty?
        catalog_roots_bound == true ?
          'no projected-away finite name overlaps the bound ENUM_METHODS catalog' :
          'no bound ENUM_METHODS catalog root can reintroduce projected-away names'
      else
        'bound ENUM_METHODS roots are reintroduced at their legacy finite-name queue positions'
      end
      {'scheduled_root_names'=>scheduled,
        'catalog_reintroduced_names'=>reintroduced,
        'catalog_reintroduction_reason'=>reason,
        'candidate_only'=>true, 'selection_authorized'=>false,
        'retention_authorized'=>false}
    rescue StandardError, SystemStackError
      fallback_names = valid_finite_names?(legacy_names) ? legacy_names.uniq : nil
      {'scheduled_root_names'=>fallback_names, 'catalog_reintroduced_names'=>[],
        'catalog_reintroduction_reason'=>'catalog scheduling failed closed to the legacy finite-name union',
        'candidate_only'=>true, 'selection_authorized'=>false,
        'retention_authorized'=>false}
    end

    def valid_row?(row)
      return false unless row.is_a?(Hash)
      role = row['selector_role']
      return false unless ROLES.include?(role)
      return false unless row['site_id'].is_a?(String) && row['site_id'].match?(/\A[0-9a-f]{64}\z/)
      return false unless row['owner'].is_a?(String) && row['callee'].is_a?(String)
      return false unless row['offset'].is_a?(Integer) && row['offset'] >= 0
      return false unless row['selector_expression'].is_a?(String) && row['source_reason'].is_a?(String)
      return false unless RETENTION_RULES.include?(row['retention_rule'])
      return false unless row['selector_superset_ids'].nil? ||
        (row['selector_superset_ids'].is_a?(Array) && !row['selector_superset_ids'].empty? &&
          row['selector_superset_ids'].all? { |id| id.is_a?(Integer) && id >= 0 } &&
          row['selector_superset_ids'] == row['selector_superset_ids'].uniq.sort)
      return false unless row['selector_superset_names'].nil? ||
        (valid_finite_names?(row['selector_superset_names']) &&
          !row['selector_superset_names'].empty? &&
          row['selector_superset_names'] == row['selector_superset_names'].uniq.sort)
      return false unless row['selector_superset_ids'].nil? == row['selector_superset_names'].nil?
      if role == 'metadata_observation'
        return false unless row['classification'] == 'metadata_only_lookup'
        return false unless %w[preserve_lookup_and_method_metadata
          preserve_all_lookup_and_method_metadata].include?(row['retention_rule'])
      else
        return false unless RUBY_DISPATCH_CLASSIFICATIONS.include?(row['classification'])
        return false if row['retention_rule'].start_with?('preserve_')
        return false if row['classification'] == 'finite_selector_superset' &&
          row['selector_superset_ids'].nil?
      end

      true
    end
    private_class_method :valid_row?

    def valid_finite_names?(names)
      names.is_a?(Array) && names.all? do |name|
        name.is_a?(String) && name.valid_encoding?
      end
    end
    private_class_method :valid_finite_names?

    def metadata_obligations(rows)
      return [] unless rows.is_a?(Array)

      rows.filter_map do |row|
        next unless row.is_a?(Hash) && row['selector_role'] == 'metadata_observation'

        row.slice(*FIELDS).merge(
          'obligation'=>'preserve_lookup_and_method_metadata',
          'executes_ruby_body'=>false,
          'candidate_only'=>true
        )
      end
    end
    private_class_method :metadata_obligations

    def unclassified_rows(rows)
      return [] unless rows.is_a?(Array)

      rows.filter_map do |row|
        next if valid_row?(row)

        row.is_a?(Hash) ? row.slice(*FIELDS) : {'untrusted_row_type'=>row.class.name}
      end
    end
    private_class_method :unclassified_rows

    def array_enum_lookup_only_profile(report, emitted_wat, emitted_symbol_ids)
      failure = {'verified'=>false,
        'reason'=>'fresh audited WAT or emitted symbol table is unavailable',
        'candidate_only'=>true}
      return failure unless emitted_wat.is_a?(String) && emitted_symbol_ids.is_a?(Hash)

      coverage = report['coverage']
      wat_sha = coverage.is_a?(Hash) && coverage['wat_sha256']
      return failure unless wat_sha.is_a?(String) &&
        Digest::SHA256.hexdigest(emitted_wat) == wat_sha

      function = extract_function(emitted_wat, SAFE_LOOKUP_OWNER)
      return failure.merge('reason'=>'audited lookup helper function was not found') unless function

      function_hash = Digest::SHA256.hexdigest(function)
      audited_functions = report['native_function_sha256']
      return failure.merge('reason'=>'lookup helper WAT hash does not match the fresh audit') unless
        audited_functions.is_a?(Hash) && audited_functions[SAFE_LOOKUP_OWNER] == function_hash

      symbol_ids = boolean_lookup_symbol_pairs(function)
      return failure.merge('reason'=>'lookup helper does not match the closed boolean-guard source shape') unless symbol_ids

      {'verified'=>true,
        'function'=>SAFE_LOOKUP_OWNER,
        'function_sha256'=>function_hash,
        'wat_sha256'=>wat_sha,
        'checked_lookup_symbol_id_count'=>symbol_ids.length,
        'semantics'=>'each lookup is compared with its expected step target and the function returns only boolean 1/0; no Ruby body execution edge occurs here',
        'candidate_only'=>true,
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'symbol_pairs'=>symbol_ids}
    end
    private_class_method :array_enum_lookup_only_profile

    def safe_array_enum_metadata_site_ids(rows, profile, emitted_symbol_ids)
      return Set.new unless profile['verified'] == true

      pairs = profile.fetch('symbol_pairs').to_set
      rows.filter_map do |row|
        ids = row['selector_superset_ids']
        names = row['selector_superset_names']
        next unless row['owner'] == SAFE_LOOKUP_OWNER && row['callee'] == '$vm_lookup'
        next unless ids.is_a?(Array) && ids.length == 1 && names.is_a?(Array) && names.length == 1
        id = ids.first
        name = names.first
        method_index = NativeValues::ENUM_METHODS.index(name)
        next unless NativeValues::ENUM_STEP_METHODS.include?(name) && method_index
        next unless emitted_symbol_ids[name] == id && pairs.include?([method_index, id])
        next unless row['selector_expression'] == "(i32.const #{id})"
        next unless row['retention_rule'] == 'preserve_lookup_and_method_metadata'
        next unless site_id_matches_report?(row, profile.fetch('wat_sha256'))

        row['site_id']
      end.to_set
    rescue StandardError, SystemStackError
      Set.new
    end
    private_class_method :safe_array_enum_metadata_site_ids

    def site_id_matches_report?(row, wat_sha)
      offset = row['offset']
      return false unless offset.is_a?(Integer) && row['owner'].is_a?(String) && row['callee'].is_a?(String)

      expected = Digest::SHA256.hexdigest([wat_sha, offset, row['owner'], row['callee']].join("\0"))
      row['site_id'] == expected
    end
    private_class_method :site_id_matches_report?

    # Parse only the small closed generated helper shape. Any new operation,
    # return value, callback, or formatting change disables metadata-name
    # omission and restores the legacy compatibility root.
    def boolean_lookup_symbol_pairs(function)
      normalized = strip_wat_comments(function).gsub(/\s+/, '')
      return nil unless normalized.start_with?(FUNCTION_PREFIX) && normalized.end_with?(FUNCTION_SUFFIX)

      guard_text = normalized.byteslice(FUNCTION_PREFIX.bytesize,
        normalized.bytesize - FUNCTION_PREFIX.bytesize - FUNCTION_SUFFIX.bytesize)
      matches = guard_text.to_enum(:scan, LOOKUP_GUARD).map { Regexp.last_match }
      return nil if guard_text.empty? || matches.empty? || matches.map(&:to_s).join != guard_text

      pairs = matches.map do |match|
        [Integer(match[:method_index]), Integer(match[:symbol_id])]
      end
      return nil unless pairs.uniq.length == pairs.length &&
        pairs.map(&:first).uniq.length == pairs.length &&
        pairs.map(&:last).uniq.length == pairs.length

      pairs
    rescue ArgumentError, EncodingError
      nil
    end
    private_class_method :boolean_lookup_symbol_pairs

    def extract_function(wat, function_name)
      bytes = wat
      depth = 0
      index = 0
      target_count = 0
      target_start = nil
      target_finish = nil
      target_parent_depth = nil
      while (index = bytes.index(WAT_STRUCTURAL_BYTES, index))
        byte = bytes.getbyte(index)
        next_byte = bytes.getbyte(index + 1)
        if byte == 59 && next_byte == 59
          newline = bytes.index("\n".b, index + 2)
          index = newline ? newline + 1 : bytes.bytesize
        elsif byte == 40 && next_byte == 59
          comment_depth = 1
          index += 2
          while index < bytes.bytesize && comment_depth.positive?
            nested = bytes.index('(;'.b, index)
            closing = bytes.index(';)'.b, index)
            return nil unless closing

            if nested && nested < closing
              comment_depth += 1
              index = nested + 2
            else
              comment_depth -= 1
              index = closing + 2
            end
          end
          return nil unless comment_depth.zero?
        elsif byte == 34
          closed = false
          index += 1
          while (special = bytes.index(WAT_STRING_BREAK_BYTES, index))
            if bytes.getbyte(special) == 92
              index = special + 2
            else
              closed = true
              index = special + 1
              break
            end
          end
          return nil unless closed
        elsif byte == 40
          if depth == 1 && top_level_function_name(bytes, index) == function_name
            target_count += 1
            return nil if target_count > 1

            target_start = index
            target_parent_depth = depth
          end
          depth += 1
          index += 1
        elsif byte == 41
          depth -= 1
          return nil if depth.negative?
          if target_start && target_finish.nil? && depth == target_parent_depth
            target_finish = index + 1
          end
          index += 1
        else
          index += 1
        end
      end
      return nil unless depth.zero? && target_count == 1 && target_finish

      bytes.byteslice(target_start, target_finish - target_start)
    end
    private_class_method :extract_function

    def top_level_function_name(bytes, open_index)
      index = skip_wat_layout(bytes, open_index + 1)
      atom, index = read_wat_atom(bytes, index)
      return nil unless atom == 'func'

      index = skip_wat_layout(bytes, index)
      name, = read_wat_atom(bytes, index)
      name
    end
    private_class_method :top_level_function_name

    def skip_wat_layout(bytes, index)
      while index < bytes.bytesize
        byte = bytes.getbyte(index)
        next_byte = bytes.getbyte(index + 1)
        if byte <= 32
          index += 1
        elsif byte == 59 && next_byte == 59
          newline = bytes.index("\n".b, index + 2)
          index = newline ? newline + 1 : bytes.bytesize
        elsif byte == 40 && next_byte == 59
          comment_depth = 1
          index += 2
          while index < bytes.bytesize && comment_depth.positive?
            if bytes.getbyte(index) == 40 && bytes.getbyte(index + 1) == 59
              comment_depth += 1
              index += 2
            elsif bytes.getbyte(index) == 59 && bytes.getbyte(index + 1) == 41
              comment_depth -= 1
              index += 2
            else
              index += 1
            end
          end
          return bytes.bytesize unless comment_depth.zero?
        else
          break
        end
      end
      index
    end
    private_class_method :skip_wat_layout

    def read_wat_atom(bytes, index)
      return [nil, index] if index >= bytes.bytesize
      byte = bytes.getbyte(index)
      return [nil, index] if byte <= 32 || [34, 40, 41].include?(byte)

      start = index
      while index < bytes.bytesize
        byte = bytes.getbyte(index)
        next_byte = bytes.getbyte(index + 1)
        break if byte <= 32 || [34, 40, 41].include?(byte) ||
          (byte == 59 && [59, 40].include?(next_byte))

        index += 1
      end
      [bytes.byteslice(start, index - start), index]
    end
    private_class_method :read_wat_atom

    def strip_wat_comments(text)
      bytes = text.b
      out = String.new(encoding: Encoding::BINARY)
      index = 0
      in_string = false
      escaped = false
      block_comment_depth = 0
      while index < bytes.bytesize
        byte = bytes.getbyte(index)
        next_byte = bytes.getbyte(index + 1)
        if block_comment_depth.positive?
          if byte == 40 && next_byte == 59
            block_comment_depth += 1
            index += 2
          elsif byte == 59 && next_byte == 41
            block_comment_depth -= 1
            index += 2
          else
            index += 1
          end
          next
        elsif in_string
          out << byte
          if escaped
            escaped = false
          elsif byte == 92
            escaped = true
          elsif byte == 34
            in_string = false
          end
          index += 1
          next
        elsif byte == 59 && next_byte == 59
          newline = bytes.index("\n".b, index + 2)
          index = newline ? newline + 1 : bytes.bytesize
          next
        elsif byte == 40 && next_byte == 59
          block_comment_depth = 1
          index += 2
          next
        end
        in_string = true if byte == 34
        out << byte
        index += 1
      end
      out
    end
    private_class_method :strip_wat_comments

    def fallback(finite_names, obligations, reason, unclassified_rows: [])
      names = valid_finite_names?(finite_names) ? finite_names.uniq.sort : nil
      {
        'status'=>'legacy_finite_name_fallback',
        'root_names'=>names,
        'ruby_dispatch_names'=>nil,
        'compatibility_root_names'=>names,
        'omitted_lookup_only_names'=>[],
        'metadata_names'=>nil,
        'metadata_obligations'=>obligations,
        'unclassified_selector_rows'=>unclassified_rows,
        'lookup_only_source_profile'=>{'verified'=>false,
          'reason'=>'role partition fallback prevents metadata-name omission',
          'candidate_only'=>true},
        'fallback_reason'=>reason,
        'candidate_only'=>true,
        'selection_authorized'=>false,
        'retention_authorized'=>false
      }
    end
    private_class_method :fallback
  end
end
