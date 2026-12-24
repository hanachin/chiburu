# frozen_string_literal: true

module ChiburuBuild
  # One list element becomes one fresh Ruby Hash. The WIT record supplies the
  # wire order and physical types. The adapter describes the Ruby interpretation
  # of an entry's tag (or its single, untagged value).
  module RowMap
    def self.attach(op, spec)
      unless spec.is_a?(Hash) && (spec.keys - %w[field key tag variants share_layout]).empty? &&
             spec.fetch('key', nil).is_a?(String) && [true, false].include?(spec.fetch('share_layout', true))
        raise ArgumentError, 'invalid row_map declaration'
      end
      # Named record definitions are shared by the WIT parser. A mapping
      # belongs to this operation and field, never to all uses of the type.
      op['result'] = JSON.parse(JSON.generate(op.fetch('result')))
      result = op.fetch('result').fetch('args').first
      result = result.dig('fields', spec['field']) if spec.key?('field')
      row = result&.dig('args', 0)
      unless result&.fetch('kind', nil) == 'list' && row&.fetch('kind', nil) == 'record' && row['fields'].size == 1
        raise ArgumentError, 'row_map requires a list of single-field row records'
      end
      entries, columns = row['fields'].first
      fields = columns.dig('args', 0, 'fields') if columns['kind'] == 'list'
      key = spec['key']
      tag = spec['tag']
      unless fields && fields.keys.first == key && fields[key]['kind'] == 'string' &&
             (!spec.key?('tag') || (tag.is_a?(String) && fields.keys[1] == tag && fields[tag]['kind'] == 'u8'))
        raise ArgumentError, 'row_map entries must start with a string key and optional u8 tag'
      end
      payloads = fields.drop(tag ? 2 : 1).map do |name, type|
        kind = type['kind']
        kind = 'bytes' if kind == 'list' && type.dig('args', 0, 'kind') == 'u8'
        raise ArgumentError, "unsupported row_map payload #{name}" unless %w[s64 string bytes bool].include?(kind)
        {'name' => name, 'kind' => kind}
      end
      if tag
        values = spec['variants']
        raise ArgumentError, 'expected 1..256 tag variants' unless values.is_a?(Array) && values.size.between?(1, 256)
        # Invalid tags must fail in the JS adapter even on a public frame,
        # so Ruby can handle the error before guest decoding.
        fields[tag]['max'] = values.size - 1
        names = payloads.map { |p| p['name'] }
        variants = values.map do |value|
          next value if [nil, true, false].include?(value)
          names.index(value) || raise(ArgumentError, "unknown row_map variant #{value.inspect}")
        end
      else
        raise ArgumentError, 'untagged entries require one value' unless payloads.size == 1 && !spec.key?('variants')
        variants = [0]
      end
      result['row_map'] = {'entries' => entries, 'key' => key, 'tag' => tag, 'payloads' => payloads,
                           'variants' => variants, 'flag' => 0}
      result['row_map']
    end
  end
end
