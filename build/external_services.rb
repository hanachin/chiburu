# frozen_string_literal: true

require_relative '../compiler/ruby/host/contract'
require_relative 'row_map'

module ChiburuBuild
  # The analyzer and the packager consume the same WIT operations. Only
  # bundled services can specify private codecs and legacy import names.
  module ExternalServices
    CATALOG = File.expand_path('../src/contracts/external_services.json', __dir__)
    ROOT = File.expand_path('../runtime/host', __dir__)
    RESERVED = %w[application rack clock regexp regexp-bulk json uri query multipart timestamp time
                  stdio date-format returning-string vm-time constructor].freeze

    def self.operations(spec, flags, bundled: false)
      keys = %w[adapter async binding class factory wit row_maps]
      keys += %w[codec module] if bundled
      unless spec.is_a?(Hash) && (spec.keys - keys).empty? &&
             spec.values_at('adapter', 'binding', 'class', 'factory', 'wit').all? { |s| s.is_a?(String) && !s.empty? } &&
             spec['class'].match?(/\A[A-Z]\w*(?:::[A-Z]\w*)*\z/) && !spec['class'].start_with?('Host::') &&
             spec['factory'].match?(/\A[A-Za-z_]\w*\z/) && spec['binding'].match?(/\A[A-Za-z]\w*\z/) &&
             [true, false].include?(spec['async'])
        raise ArgumentError, 'invalid host_services entry'
      end

      wit = bundled ? File.join(ROOT, spec['wit']) : spec['wit']
      contract = ChiburuWIT::Contract.new(File.read(wit))
      unless contract.ir['world'] == 'host' && !contract.ir['exports'] && contract.ir['interfaces'].size == 1
        raise ArgumentError, "expected a host world importing one interface in #{wit}"
      end
      ops = contract.operations
      if ops.empty? || ops.any? { |op| op['result']['kind'] != 'result' }
        raise ArgumentError, "expected result<T, string> operations in #{wit}"
      end
      if spec['codec'] && ops.size != 1
        raise ArgumentError, "a private codec requires a single operation in #{wit}"
      end
      maps = spec.fetch('row_maps', {})
      unless maps.is_a?(Hash) && (maps.keys - ops.map { |op| op['name'] }).empty? && !(spec['codec'] && !maps.empty?)
        raise ArgumentError, 'row_maps must name declared WIT operations'
      end
      details = spec.except('wit', 'row_maps')
      details['adapter'] = File.realpath(details['adapter']) unless bundled
      ops.map do |op|
        if maps.key?(op['name'])
          mapping = maps.fetch(op['name'])
          layout = RowMap.attach(op, mapping)
          # Bit zero belongs to the query parser. If the per-request mask
          # fills up, the remaining lists keep the public WIT representation.
          layout['flag'] = flags.shift || 0 if mapping.fetch('share_layout', true)
        end
        op.except('id').merge(details)
      end
    end

    def self.flags = (1..31).map { |index| 1 << index }

    def self.builtins(flags = self.flags)
      specs = JSON.parse(File.read(File.join(ROOT, 'services.json')))
      {'operations' => specs.flat_map { |spec| operations(spec, flags, bundled: true) }}
    end

    def self.application(specs)
      raise ArgumentError, 'host_services must be an array' unless specs.is_a?(Array)
      flags = self.flags
      catalog = builtins(flags)
      unless File.read(CATALOG) == JSON.pretty_generate(catalog) + "\n"
        raise 'external service declarations changed, run ruby build/external_services.rb and rebuild the compiler'
      end
      used = catalog.fetch('operations')
      interfaces = RESERVED + used.map { |op| op['interface'] }
      owners = used.map { |op| op['class'] }
      specs.flat_map do |spec|
        ops = operations(spec, flags)
        interface = ops.first.fetch('interface')
        if interfaces.include?(interface) || owners.include?(spec['class'])
          raise ArgumentError, "duplicate or reserved Host interface or class: #{interface}, #{spec['class']}"
        end
        interfaces << interface
        owners << spec['class']
        ops
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  services = ChiburuBuild::ExternalServices
  File.write(services::CATALOG, JSON.pretty_generate(services.builtins) + "\n")
end
