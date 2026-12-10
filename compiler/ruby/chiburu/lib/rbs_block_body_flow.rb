# frozen_string_literal: true
require_relative 'closure_values'
require_relative 'opcode_register_effects'
require_relative 'fact_effects'

module ChiburuPrototype
  # A first vertical slice: a leaf method's current block, aliases and normal
  # returns. Calls/raises still execute. No heap or effect promise comes from RBS.
  class RbsBlockBodyFlow
    def self.prove(record:, names:, runtime_bound:)
      return {} unless runtime_bound && names && record['children'] == [] && record.fetch('catch_handlers', []).empty?
      rows = record['instructions']
      return {} unless rows.is_a?(Array) && rows.first&.dig('op') == 'ENTER' &&
        rows.count { |r| r['op'] == 'ENTER' } == 1
      spec = ClosureValues::PositionalEntry.decode(rows.first['args'][0])
      return {} unless spec.values_at(:optional, :rest, :post, :keywords, :keyword_rest, :no_block).all?(&:zero?)
      slot = 1 + spec[:required]
      return {} unless record['nlocals'].is_a?(Integer) && record['nregs'].is_a?(Integer) &&
        slot < record['nlocals'] && slot < record['nregs']
      aliases = spec[:block] == 1 ? {slot=>true} : {}
      sites = {}
      rows.each_with_index do |ins, index|
        a = ins['args']
        return {} unless a.is_a?(Array) && a.all? { |x| x.is_a?(Integer) }
        format = OpcodeRegisterEffects::FORMATS[ins['op']]
        return {} unless format && a.length == OpcodeRegisterEffects::ARITIES[format]
        return {} if %w[JMP JMPIF JMPNOT JMPNIL JMPUW GETUPVAR SETUPVAR].include?(ins['op'])
        return {} if ins.key?('core_fixed') || ins.key?('core_operation')
        case ins['op']
        when 'ENTER', 'NOP' then next
        when 'MOVE'
          value = aliases[a[1]]; aliases.delete(a[0]); aliases[a[0]] = true if value
        when 'BLKPUSH'
          # Lexical depth zero and an empty current positional frame only.
          return {} unless a.length == 2 && a[1] == 0 && spec[:required] == 0
          aliases[a[0]] = true
        when 'BLKCALL', 'SEND0', 'SEND', 'SSEND0', 'SSEND'
          receiver = a[0]
          return {} unless receiver.is_a?(Integer) && receiver.between?(1, record['nregs'] - 1)
          count = ins['op'] == 'BLKCALL' ? a[1] : (ins['op'].end_with?('0') ? 0 : a[2])
          return {} unless count.is_a?(Integer) && count.between?(0, 14)
          return {} unless receiver + count < record['nregs']
          unless ins['op'] == 'BLKCALL'
            return {} unless a[1] >= 0 && record['symbols'][a[1]].is_a?(String)
            if FactEffects::FRAME_PUBLICATION_SELECTORS.include?(record['symbols'][a[1]])
              # Facts at earlier calls remain valid. A published frame cannot
              # supply block identity at any later call in this activation.
              aliases.clear
              next
            end
          end
          current_block = aliases[receiver] && (ins['op'] == 'BLKCALL' ||
            (ins['op'].start_with?('SEND') && record['symbols'][a[1]] == 'call'))
          sites[index] = names if current_block && count.zero?
          # No closure over this leaf frame: native calls write outgoing area.
          aliases.delete_if { |reg, _| reg >= receiver || reg >= record['nlocals'] }
        when 'RETURN', 'RETSELF', 'RETNIL', 'RETTRUE', 'RETFALSE' then break
        else
          effect = OpcodeRegisterEffects.describe(record, ins)
          return {} unless effect.local_normal?
          effect.writes.each { |reg| aliases.delete(reg) }
        end
      end
      sites.freeze
    rescue StandardError
      {}
    end
  end
end
