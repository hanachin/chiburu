# frozen_string_literal: true
require_relative 'core'
module Chiburu
  # Experimental, uncompressed control for the micro-bytecode migration.
  # Does not add names to the public Ruby method table.
  class MicroCore
    def self.render(bytecode, abi)
      rite = Rite.new(File.binread(bytecode))
      raise 'micro body must have one leaf' unless rite.records.size == 2
      record = rite.records.fetch(1)
      raise 'micro body must have no children/catches' unless record[:rlen].zero? && record[:clen].zero?
      symbols = rite.send(:tables, record).fetch(:symbols)
      entries = JSON.parse(File.read(abi)).fetch('primitives')
      raise 'micro symbol count' unless symbols.size == entries.size
      entries.each_with_index do |p, id|
        raise 'micro ABI drift' unless p.fetch('local_symbol_index') == id && symbols[id] == p.fetch('name')
      end
      ins = rite.instructions.select { |i| (record[:code]...(record[:code]+record[:ilen])).cover?(i[:pc]) }
      ins.select { |i| i[:name].include?('SEND') }.each do |i|
        raise 'micro call opcode' unless %w[SSEND SSEND0].include?(i[:name])
        a = rite.bytes.getbyte(i[:pc]+1); si = rite.bytes.getbyte(i[:pc]+2)
        c = i[:name] == 'SSEND0' ? 0 : rite.bytes.getbyte(i[:pc]+3)
        raise 'micro call ABI' unless c == entries.fetch(si).fetch('argc') && a+c < record[:nregs]
      end
      out = Core.render(bytecode)
      out[:rust] = out[:rust].gsub('ITER_BYTES','MICRO_BYTES').gsub('ITER_IREPS','MICRO_IREPS').gsub('MAX_PROGRAM+','MAX_PROGRAM+ITER_BYTES.len()+') +
        "const MICRO_ARITY: [u8;#{entries.size}] = #{entries.map { |p| p.fetch('argc') }.inspect};\n"
      out[:rust] += entries.each_with_index.map { |p,id| "const MICRO_#{p.fetch('name').delete_prefix('__p_').upcase}:usize=#{id};" }.join("\n") + "\n"
      out
    end
  end
end
