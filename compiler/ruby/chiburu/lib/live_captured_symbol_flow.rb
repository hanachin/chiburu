# frozen_string_literal: true
require 'set'
require_relative 'block_argument_flow'
require_relative 'fact_effects'
module ChiburuPrototype
  # A Symbol's bytes cannot change, but the captured cell can be replaced.
  # Both subsequent parent writes (including loop-back paths) and every
  # descendant SETUPVAR must therefore be ruled out at closure creation.
  module LiveCapturedSymbolFlow
    EXTRA_WRITES_A=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB BLKCALL
      BLOCK LAMBDA GETCONST GETMCNST GETIDX GETIDX0 ARRAY ARRAY2 HASH].freeze
    module_function
    def prove(snapshot:,record:,instruction:,state:,runtime_bound:,stable_slot:,successors:)
      return {} unless runtime_bound==true && record.is_a?(Hash) && state.is_a?(Hash) &&
        %w[BLOCK LAMBDA].include?(instruction['op']) && record['catch_handlers']==[]
      rows=record['instructions']; index=rows.index { |row|row.equal?(instruction) }
      return {} unless index && CallableBodyClosure.new(snapshot).analyze_record(record).complete?
      operands=BlockArgumentFlow.new(snapshot)
      return {} unless operands.send(:validate_frame,record)[:valid] &&
        operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      return {} if rows.any? do |row|
        %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(row['op']) &&
          FactEffects::FRAME_PUBLICATION_SELECTORS.include?(record['symbols'][row['args'][1]])
      end
      future=Set.new; queue=[index]
      until queue.empty?
        at=queue.pop;next unless future.add?(at)
        row=rows.fetch(at); effect=OpcodeRegisterEffects.describe(record,row)
        return {} unless effect.local_normal? || EXTRA_WRITES_A.include?(row['op'])
        if %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(row['op'])
          return {} if FactEffects::FRAME_PUBLICATION_SELECTORS.include?(record['symbols'][row['args'][1]])
        end
        queue.concat(successors.call(at))
      end
      state.each_with_object({}) do |(slot,fact),out|
        next unless slot.is_a?(Integer) && slot>0 && slot<record['nlocals'] &&
          fact.is_a?(MethodEntryNameFlow::SymbolNameSet) && stable_slot.call(slot)==true
        next unless future.all? do |at|
          row=rows[at]; effect=OpcodeRegisterEffects.describe(record,row)
          effect.local_normal? ? !effect.writes.include?(slot) : row['args'][0]!=slot
        end
        out[[0,slot]]=fact
      end
    rescue StandardError, SystemStackError
      {}
    end
  end
end
