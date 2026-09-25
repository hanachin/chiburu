# frozen_string_literal: true

module Chiburu
  module OperandFeatures
    module_function

    def for(rite, instructions)
      flags = []
      instructions.each do |entry|
        name = entry.fetch(:name)
        pc = entry.fetch(:pc)
        case name
        when "SSEND", "SSENDB", "SEND", "SENDB", "SUPER"
          arguments = rite.bytes.getbyte(pc + (name == "SUPER" ? 2 : 3))
          keywords = arguments >> 4
          flags << "op_keywords" unless keywords.zero?
          flags.concat(name == "SUPER" ? %w[op_kw_forward op_kw_splat op_hash] : %w[op_kw_splat op_hash]) if keywords == 15
          flags.concat(%w[op_splat_call op_array]) if name != "SUPER" && (arguments & 15) == 15
        when "ENTER"
          raw = rite.slice(pc + 1, 3).bytes.reduce(0) { |value, byte| (value << 8) | byte }
          flags.concat(%w[op_rest op_array]) unless ((raw >> 12) & 1).zero?
          flags << "op_keywords" unless ((raw >> 2) & 31).zero? && ((raw >> 1) & 1).zero?
          flags.concat(%w[op_kwrest op_hash]) unless ((raw >> 1) & 1).zero?
          flags.concat(%w[op_blkpush op_closure]) unless (raw & 1).zero?
          flags.concat(%w[op_message op_exception op_string op_blkpush op_closure]) unless (raw & 0x800000).zero?
        end
      end
      flags.uniq
    end
  end
end
