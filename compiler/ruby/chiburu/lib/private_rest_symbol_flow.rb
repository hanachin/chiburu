# frozen_string_literal: true
require_relative 'live_captured_symbol_flow'
require_relative 'argument_prefix_relations'
module ChiburuPrototype
  # Track a one-element rest Array only while its identity is private to this
  # activation. Calls can retain it only for reviewed read-only Array paths;
  # exposure, closure publication, unknown writes, and joins lose the proof.
  module PrivateRestSymbolFlow
    REST=Object.new.freeze
    CALLS=%w[SEND SEND0 SSEND SSEND0].freeze
    ARITHMETIC=%w[EQ LT LE GT GE ADD SUB MUL DIV].freeze
    module_function
    def readonly_array_call?(selector,snapshot,owners,records)
      return false unless %w[size length empty?].include?(selector) && owners.is_a?(Set)
      tables=%w[methods core_methods]
      matches=tables.flat_map do |table|
        value=snapshot[table];return false unless value.is_a?(Hash)
        value.filter_map { |key,id| [table,key,id] if key.is_a?(String) && owners.include?(key.split('#',2)[0]) && key.split('#',2)[1]==selector }
      end
      aliases=snapshot.fetch('method_native_aliases',{})
      return false unless aliases.is_a?(Hash)
      return false if aliases.keys.any? { |key|key.to_s.end_with?("##{selector}") }
      return false if snapshot.fetch('classes',{}).values.any? do |row|
        undefines=row['undefined_methods'];undefines && (!undefines.is_a?(Array) || undefines.include?(selector))
      end
      return matches.empty? if %w[size length].include?(selector)
      distinct=matches.map { |_,key,id|[key,id] }.uniq
      return false unless distinct.length==1 && distinct[0][0]=='Array#empty?' &&
        snapshot.fetch('core_methods',{})['Array#empty?']==distinct[0][1]
      r=records[distinct[0][1]];return false unless r && r['children']==[] && r['catch_handlers']==[]
      rows=r['instructions'];return false unless rows.is_a?(Array) && rows.length==5
      return false unless rows.map { |i|i['op'] }==%w[ENTER SSEND0 LOADI_0 EQ RETURN]
      return false unless rows.map { |i|i['args'] }.values_at(0,2,3,4)==[[0],[3],[2],[2]]
      call=rows[1]
      call['args'].is_a?(Array) && call['args'].length==2 && call['args'][0]==2 &&
        r['symbols'][call['args'][1]]=='length' && call['core_operation']=='__core_array_length' &&
        rows.none? { |i|i.key?('core_fixed') } && rows.values_at(0,2,3,4).none? { |i|i.key?('core_operation') }
    rescue StandardError
      false
    end
    def compute(snapshot:,record:,context:,runtime_bound:,readonly_call:,successors:)
      return {} unless runtime_bound==true && context.is_a?(Hash) && context['present']==true &&
        context['keywords']=='none' && ArgumentPrefixRelations.following(context)&.dig('present')==false
      names=ArgumentPrefixRelations.symbol(context['names']);return {} unless names
      rows=record['instructions'];entry=rows&.first
      return {} unless rows.is_a?(Array) && rows.none? { |row|row.key?('core_operation') || row.key?('core_fixed') }
      return {} unless entry && entry['op']=='ENTER' && entry['args'].length==1 && record['catch_handlers']==[]
      spec=ClosureValues::PositionalEntry.decode(entry['args'][0])
      return {} unless spec.values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest)==[0,0,1,0,0,0]
      return {} unless CallableBodyClosure.new(snapshot).analyze_record(record).complete?
      operands=BlockArgumentFlow.new(snapshot)
      return {} unless operands.send(:validate_frame,record)[:valid] &&
        operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      states={0=>{}};queue=[0];changes=0
      until queue.empty?
        at=queue.shift;input=states.fetch(at);row=rows[at];op=row['op'];args=row['args'];out=input.dup
        effect=OpcodeRegisterEffects.describe(record,row)
        if op=='ENTER'
          out={1=>REST}
        elsif op=='MOVE'
          out.delete(args[0]);out[args[0]]=input[args[1]] if input.key?(args[1])
        elsif %w[LOADI__1 LOADI_0].include?(op)
          out[args[0]]=op=='LOADI__1' ? -1 : 0
        elsif op=='GETIDX' && input[args[0]].equal?(REST) && [-1,0].include?(input[args[0]+1])
          out.delete(args[0])
        elsif CALLS.include?(op)
          selector=record['symbols'][args[1]]
          count=%w[SEND0 SSEND0].include?(op) ? 0 : args[2]
          if !count.is_a?(Integer) || count>=15 || FactEffects::FRAME_PUBLICATION_SELECTORS.include?(selector)
            out={}
          else
            receiver=%w[SEND SEND0].include?(op) && input[args[0]].equal?(REST)
            argument=(1..count).any? { |n|input[args[0]+n].equal?(REST) }
            out={} if argument || receiver && !(count==0 && readonly_call.call(selector)==true)
            out.delete(args[0])
          end
        elsif ARITHMETIC.include?(op)
          out={} if input[args[0]].equal?(REST) || input[args[0]+1].equal?(REST)
          out.delete(args[0])
        elsif %w[GETCONST GETMCNST GETUPVAR].include?(op)
          out={} if op=='GETMCNST' && input[args[0]].equal?(REST)
          out.delete(args[0])
        elsif effect.local_normal?
          effect.writes.each { |slot|out.delete(slot) }
        else
          out={}
        end
        successors.call(at).each do |dest|
          old=states[dest]
          merged=old ? old.select { |slot,value|out.key?(slot) && out[slot]==value } : out
          next if old==merged
          states[dest]=merged;queue << dest unless queue.include?(dest)
          changes+=1;return {} if changes>[rows.length*12,4096].max
        end
      end
      states.each_with_object({}) do |(index,state),sites|
        row=rows[index];args=row['args']
        next unless row['op']=='GETIDX' && state[args[0]].equal?(REST) && [-1,0].include?(state[args[0]+1])
        sites[index]=names
      end
    rescue StandardError, SystemStackError
      {}
    end
  end
end
