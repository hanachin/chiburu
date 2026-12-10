# frozen_string_literal: true
module ChiburuWIT
  # Source locations are diagnostic metadata, while pools and instructions may
  # contain executable __FILE__ values. Normalize only the two diagnostic path
  # fields; all line/column data and executable values remain in the digest.
  module BoundaryBodyFingerprint
    POLICY_PATH = File.join(__dir__, 'closed_rack_portable_boundary.json').freeze
    SOURCE_NAMES = %w[generated/application.rb application.rb].freeze
    module_function

    def diagnostic_path(path)
      raise ArgumentError, 'unrecognized boundary diagnostic source' unless path.is_a?(String)
      name = SOURCE_NAMES.find { |source| path.end_with?('/host/' + source) }
      raise ArgumentError, 'unrecognized boundary diagnostic source' unless name
      'wit-boundary://' + name
    end

    def fingerprint(snapshot, id)
      records = snapshot.fetch('ireps').dup
      pending = [id]; seen = {}
      until pending.empty?
        current = pending.pop
        next if seen[current]
        seen[current] = true
        row = records.fetch(current)
        normalized = row.dup
        if row.key?('source_location')
          path, *location = row.fetch('source_location')
          normalized['source_location'] = [diagnostic_path(path), *location]
        end
        if row.key?('debug_source_maps')
          normalized['debug_source_maps'] = row.fetch('debug_source_maps').map do |map|
            map.merge('file' => diagnostic_path(map.fetch('file')))
          end
        end
        records[current] = normalized
        pending.concat(row.fetch('children'))
      end
      ChiburuPrototype::CoreSemanticUpgrade.fingerprint(snapshot.merge('ireps' => records), id)
    end

    def matches?(snapshot, id, key, original_policy_path)
      policy = JSON.parse(File.read(POLICY_PATH))
      return false unless policy['schema'] == 'closed-rack-diagnostic-paths-v1' &&
        policy['original_policy_sha256'] == Digest::SHA256.file(original_policy_path).hexdigest
      expected = policy.fetch('methods').fetch(key)
      fingerprint(snapshot, id) == expected.fetch('body') &&
        ChiburuPrototype::CoreSemanticUpgrade.metadata_fingerprint(snapshot, id) == expected.fetch('metadata')
    rescue KeyError, TypeError, ArgumentError, JSON::ParserError
      false
    end
  end
end
