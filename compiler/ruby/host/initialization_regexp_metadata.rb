# frozen_string_literal: true

module ChiburuWIT
  # Metadata describes a Ruby regexp, not the capabilities of the request-time
  # JS translator. Merely loading a library must not compile unreachable regexps
  # for the target. Reachable patterns still pass the existing AOT/JS contracts.
  module InitializationRegexpMetadata
    def dispatch(receiver, name, arguments, record, ins, block: nil, keywords: [])
      object = core_object(receiver)
      unless object && object['kind'] == 'ClassRef' && object['name'] == 'Host::Regexp' && name == '__wit_metadata'
        return super
      end
      core_arity!(arguments, 2)
      source, options = arguments.map { |value| wit_export_value(value) }
      unless source.is_a?(String) && options.is_a?(Integer) && options >= 0 &&
             (options & ~55).zero? && !((options & 16) != 0 && (options & 32) != 0)
        core_error('RegexpError', 'unsupported Regexp options')
      end
      source = source.dup.force_encoding(Encoding::UTF_8)
      core_error('RegexpError', 'invalid Unicode string') unless source.valid_encoding?
      begin
        regexp = ::Regexp.new(source, options)
      rescue ::RegexpError, ::ArgumentError => error
        core_error('RegexpError', error.message)
      end
      encoding = {Encoding::UTF_8 => 'UTF_8', Encoding::US_ASCII => 'US_ASCII', Encoding::BINARY => 'BINARY'}.fetch(regexp.encoding)
      wit_import_value('options' => regexp.options, 'encoding' => encoding,
                       'fixed' => regexp.fixed_encoding?, 'names' => regexp.names,
                       'captures' => regexp.named_captures.map { |key, indices| {'name' => key, 'indices' => indices} })
    end
  end
end

ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuWIT::InitializationRegexpMetadata)
