# frozen_string_literal: true
require_relative 'app_collections'
module ChiburuPrototype
  # Prepend to ClosureSnapshot. Disabled profile delegates byte-for-byte to the
  # old codec; enabled profile allocates all headers before relocating payload.
  module AppCollectionSnapshot
    attr_reader :app_collection_payload_offsets
    def initialize(snapshot, collection_profile: false, **options)
      @app_collections_profile = collection_profile == true || collection_profile == AppCollections::VERSION
      raise Unsupported, 'unknown app collection profile' unless collection_profile == false || collection_profile.nil? || @app_collections_profile
      super(snapshot, **options)
      if @app_collections_profile
        @objects.select { |o| o['kind'] == 'Hash' }.each do |object|
          raise Unsupported, 'app collection identity Hash unsupported' if object['compare_by_identity']
          object.fetch('entries').each do |key, _|
            next if key.nil? || key == true || key == false || key.is_a?(Integer) || (key.is_a?(Hash) && key.key?('symbol'))
            raise Unsupported, 'app collection Hash key unsupported' unless referenced(key)['kind'] == 'String'
          end
        end
      end
    end
    def object_bytes(object)
      return super unless @app_collections_profile
      case object['kind']
      when 'Array' then AppCollections::ARRAY_BYTES
      when 'Hash' then AppCollections::HASH_BYTES
      else super
      end
    end
    def allocate_offsets
      super
      return unless @app_collections_profile
      @app_collection_payload_offsets = {}
      cursor = @heap_start
      @objects.each do |object|
        count, stride, max = case object['kind']
                            when 'Array' then [object.fetch('elements').length, 8, AppCollections::MAX_ARRAY_CAPACITY]
                            when 'Hash' then [object.fetch('entries').length, 16, AppCollections::MAX_HASH_CAPACITY]
                            else next
                            end
        raise Unsupported, 'app collection snapshot capacity exceeds profile' if count > max
        @app_collection_payload_offsets[object.fetch('id')] = count.zero? ? 0 : cursor
        cursor += align(count * stride)
        raise Unsupported, 'app collection snapshot exceeds request memory budget' if cursor > 1_048_576
      end
      @heap_start = cursor
      @memory_pages = [2, (cursor + 65_535) / 65_536].max
    end
    def segments
      original = super
      return original unless @app_collections_profile
      replacements = {}; payloads = []
      @objects.each do |object|
        next unless %w[Array Hash].include?(object['kind'])
        id = object.fetch('id'); ptr = @app_collection_payload_offsets.fetch(id)
        flags = object['frozen'] ? 1 : 0
        if object['kind'] == 'Array'
          values = object.fetch('elements'); data = values.map { |v| value_bytes(v) }.join
          body = [values.length, values.length, ptr, 0].pack('V4')
          kind = 2
        else
          raise Unsupported,'AppCollection Hash cannot preserve ruby2_keywords marker' if object.fetch('ruby2_keywords_hash',false)
          entries = object.fetch('entries'); data = entries.flatten(1).map { |v| value_bytes(v) }.join
          body = [entries.length, entries.length, ptr, object['default_mode'] == 'proc' ? 1 : 0].pack('V4')
          body += value_bytes(object.fetch('default', nil)) + value_bytes(object.fetch('default_proc', nil))
          kind = 3
        end
        class_id = @snapshot.fetch('classes').fetch(object['class'] || object['kind']).fetch('id')
        replacements[@offsets.fetch(id)] = header(kind, flags, class_id, body.bytesize, id) + body
        payloads << [ptr, data] unless data.empty?
      end
      original.map { |offset, bytes| [offset, replacements.fetch(offset, bytes)] } + payloads
    end
  end
end
