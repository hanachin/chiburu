# frozen_string_literal: true
require_relative 'argument_prefix_relations'
require_relative 'fresh_array_hashcat_name_flow'
module ChiburuPrototype
  # Positional name prefixes belong to a fresh rest Array, independently of
  # the method that will consume them. Never infer a length or a last element.
  module PrivateRestPrefixFlow
    REST=Object.new.freeze
    CALLS=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    module_function
    def compute(snapshot:,record:,context:,runtime_bound:,successors:)
      return {} unless runtime_bound==true && context.is_a?(Hash) && record['catch_handlers']==[]
      rows=record['instructions'];entry=rows&.first
      return {} unless entry && entry['op']=='ENTER' && entry['args'].length==1
      spec=ClosureValues::PositionalEntry.decode(entry['args'][0])
      return {} unless spec.values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest)==[1,0,1,0,0,0]
      tail=ArgumentPrefixRelations.following(context)
      return {} unless tail && tail['present']==true && tail['names']
      return {} unless CallableBodyClosure.new(snapshot).analyze_record(record).complete?
      operands=BlockArgumentFlow.new(snapshot)
      return {} unless operands.send(:validate_frame,record)[:valid] &&
        operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      records=snapshot.fetch('ireps').to_h { |r|[r['id'],r] }
      descendants,reason=FreshArrayHashcatNameFlow.send(:descendant_records,record,records)
      return {} if reason
      return {} if descendants.map(&:first).any? do |r|
        r['instructions'].any? do |i|
          CALLS.include?(i['op']) && FactEffects::FRAME_PUBLICATION_SELECTORS.include?(r['symbols'][i['args'][1]])
        end
      end
      return {} if rows.any? { |r|r.key?('core_operation') || r.key?('core_fixed') }
      states={0=>Set.new};queue=[0];changes=0
      until queue.empty?
        at=queue.shift;input=states.fetch(at);row=rows[at];op=row['op'];args=row['args'];out=input.dup
        # Previously created blocks can observe later assignments too. Check
        # every current local alias at every instruction, including loop joins.
        captured=FreshArrayHashcatNameFlow.send(:capture_census_conflict,record,descendants,
          input.select { |slot|slot<record['nlocals'] })
        if captured
          out.clear
        elsif op=='ENTER'
          out=Set[2]
        elsif op=='MOVE'
          out.delete(args[0]);out.add(args[0]) if input.include?(args[1])
        elsif %w[BLOCK LAMBDA].include?(op)
          out.delete(args[0])
        elsif CALLS.include?(op)
          count=%w[SEND0 SSEND0].include?(op) ? 0 : args[2]
          selector=record['symbols'][args[1]]
          if !count.is_a?(Integer) || !count.between?(0,14) || FactEffects::FRAME_PUBLICATION_SELECTORS.include?(selector)
            out.clear
          else
            exposed=(1..count).map { |n|args[0]+n }
            exposed << (%w[SSEND SSEND0 SSENDB].include?(op) ? 0 : args[0])
            exposed << args[0]+count+1 if %w[SENDB SSENDB].include?(op)
            out.clear if exposed.any? { |slot|input.include?(slot) }
            out.delete(args[0])
          end
        elsif %w[ARRAY ARRAY2].include?(op)
          base=op=='ARRAY' ? args[0] : args[1];count=op=='ARRAY' ? args[1] : args[2]
          out.clear if (base...(base+count)).any? { |slot|input.include?(slot) }
          out.delete(args[0])
        elsif %w[GETCONST GETUPVAR OCLASS].include?(op)
          out.delete(args[0])
        elsif op=='GETMCNST'
          out.clear if input.include?(args[0]);out.delete(args[0])
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          if effect.local_normal?
            effect.writes.each { |slot|out.delete(slot) }
          else
            # Concatenation may invoke conversion; the input prefix is useful
            # to that instruction only. No private identity survives it.
            out.clear
          end
        end
        successors.call(at).each do |dest|
          old=states[dest];merged=old ? old & out : out.dup
          next if old==merged
          states[dest]=merged;queue << dest unless queue.include?(dest)
          changes+=1;return {} if changes>[rows.length*12,4096].max
        end
      end
      states.transform_values { |aliases|aliases.to_a.freeze }
    rescue StandardError, SystemStackError
      {}
    end
  end
end
