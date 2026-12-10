# frozen_string_literal: true

require 'json'
require 'digest'

module ChiburuPrototype
  # A compiled projection of the pinned standard Ruby core RBS signatures.
  # The catalog supplies NORMAL value types only; it never supplies dispatch,
  # world, heap, callback, exception, or control-flow evidence.
  module StandardCoreRbsNormalReturns
    VERSION = 'standard-core-rbs-normal-returns-v2'
    CATALOG_PATH = File.expand_path('standard-core-rbs-normal-returns.json', __dir__)
    EXPECTED_RBS_VERSION = '3.10.0'

    class << self
      def catalog(path = CATALOG_PATH)
        expanded = File.expand_path(path)
        @catalogs ||= {}
        return @catalogs[expanded] if @catalogs.key?(expanded)

        data = JSON.parse(File.read(expanded))
        unless data.is_a?(Hash) && data['schema'] == VERSION &&
            data['rbs_version'] == EXPECTED_RBS_VERSION && data['contracts'].is_a?(Hash) &&
            data['source_root'] == 'reference-source/rbs-3.10.0/core' && valid_source_manifest?(data)
          return @catalogs[expanded] = nil
        end
        @catalogs[expanded] = data
      rescue StandardError
        @catalogs ||= {}
        @catalogs[expanded] = nil
      end

      def valid_source_manifest?(data)
        manifest = data['source_manifest']
        return false unless manifest.is_a?(Hash) && manifest.length == data['source_files']
        source_root = File.expand_path('../reference-source/rbs-3.10.0', __dir__)
        actual_manifest = manifest.keys.sort.to_h do |relative|
          return false unless relative.start_with?('core/') && !relative.split('/').include?('..')
          path = File.join(source_root, relative)
          return false unless File.file?(path)
          [relative, Digest::SHA256.file(path).hexdigest]
        end
        return false unless actual_manifest == manifest
        digest = Digest::SHA256.hexdigest(manifest.sort.map { |path, sha| "#{path}\0#{sha}\n" }.join)
        digest == data['source_sha256']
      rescue StandardError
        false
      end

      def contract(key, path = CATALOG_PATH)
        data = catalog(path)
        data && data.fetch('contracts', {})[key]
      end
    end
  end
end
