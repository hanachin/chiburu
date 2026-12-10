# frozen_string_literal: true
require_relative '../chiburu/lib/rbs_type_contracts'

module ChiburuWIT
  # RBS names the receiver protocol of each internal native dispatcher. A
  # protocol bounds possible calls, not the class of an arbitrary argument.
  # This first integration preserves the reviewed native catalog exactly.
  # Narrowing requires an independently checked receiver/mode implementation
  # witness; editing an RBS member alone never authorizes body deletion.
  module NativeCallbackInterfaces
    PATH = File.join(__dir__, 'native_callback_interfaces.rbs').freeze
    OWNER = 'ChiburuNativeCallbackDispatch'.freeze
    EMPTY = [].freeze
    module_function

    def parse(path)
      types = ChiburuPrototype::RbsTypeContracts.new(paths: [path])
      types.methods.to_h do |mapping, _|
        owner, selector = mapping.split('#', 2)
        raise ArgumentError, 'unexpected native callback declaration' unless owner == OWNER
        [selector.freeze, types.interface_callbacks(mapping).map { |name| name.freeze }.freeze]
      end.freeze
    end

    CATALOG = parse(PATH)
    SOURCE_SHA256 = Digest::SHA256.file(PATH).hexdigest.freeze

    def validate_catalog!(catalog)
      expected = ChiburuPrototype::GenericReachability::NATIVE_CALLBACKS
      raise ArgumentError, 'native callback dispatcher inventory changed' unless catalog.keys.sort == expected.keys.sort
      catalog.each do |selector, names|
        raise ArgumentError, 'native callback interface requires implementation evidence: '+selector unless
          names == expected.fetch(selector).uniq.sort
      end
      true
    end

    def validate!
      raise ArgumentError, 'native callback RBS changed after loading' unless Digest::SHA256.file(PATH).hexdigest == SOURCE_SHA256
      validate_catalog!(CATALOG)
    end

    def callbacks(selector) = CATALOG.fetch(selector, EMPTY)

    def summary
      {'schema'=>'native-callback-rbs-v1', 'source_sha256'=>SOURCE_SHA256,
       'dispatcher_count'=>CATALOG.size, 'possible_call_count'=>CATALOG.values.sum(&:size),
       'precision'=>'reviewed catalog preserved; receiver classes and enum modes remain conservative',
       'deletion_authority'=>false}
    end
  end
end
