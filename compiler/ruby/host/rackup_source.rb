# frozen_string_literal: true
require 'prism'

module ChiburuWIT
  module RackupSource
    def self.wrap(source, path)
      source = source.delete_prefix("\uFEFF")
      raise ArgumentError, "Parsing options from the first comment line is no longer supported: #{path}" if source.match?(/^#\\/)
      parsed = Prism.parse(source, filepath:path)
      raise ArgumentError, "#{path}: Ruby parse failed: #{parsed.errors.map(&:message).join('; ')}" unless parsed.success?
      # Use the parser's data location, so __END__ inside a string/heredoc is
      # retained. Keep original lines, magic comments and lexical Object scope.
      source = source.byteslice(0, parsed.data_loc.start_offset) if parsed.data_loc
      first = parsed.value.statements&.body&.first
      source += "\n" if !first && !source.end_with?("\n")
      offset = first&.location&.start_offset || source.bytesize
      source.byteslice(0,offset) + '::Chiburu.run(::Rack::Builder.new do; ' +
        source.byteslice(offset,source.bytesize-offset) + "\nend.to_app)\n"
    end
  end
end
