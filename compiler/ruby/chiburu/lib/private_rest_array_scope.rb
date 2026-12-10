# frozen_string_literal: true
require_relative 'positional_sequence'
require_relative 'core_empty_array_query'
require_relative 'fresh_array_hashcat_name_flow'
module ChiburuPrototype
  class PrivateRestArrayScope
    def initialize(snapshot)
      @snapshot=snapshot; @cfg=CallableBodyClosure.new(snapshot)
      @operands=BlockArgumentFlow.new(snapshot)
      @query=CoreEmptyArrayQuery.new(snapshot)
    end
    def prove(record:, context:, indices:, ordinary_method_entry:, runtime_bound:, current_block_query_bound:)
      return unless runtime_bound==true && ordinary_method_entry==true && record['catch_handlers']==[]
      sequence=PositionalSequence.from_context(context)
      return unless sequence && context['keywords']=='none'
      rows=record['instructions']; entry=rows.first
      return unless entry && entry['op']=='ENTER' && entry['args'].length==1 &&
        ClosureValues::PositionalEntry.decode(entry['args'][0]).values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest)==[0,0,1,0,0,0]
      return unless @cfg.analyze_record(record).complete? && @operands.send(:validate_frame,record)[:valid] &&
        @operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      return unless rows.none? { |r|r.key?('core_operation') || r.key?('core_fixed') }
      by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      successors=rows.each_index.to_h do |i|
        edge=@cfg.send(:successors,record,i,by_pc);return if edge[:error] || edge[:indices].include?(0)
        [i,edge[:indices].select { |n|indices.include?(n) }]
      end
      descendants,reason=FreshArrayHashcatNameFlow.send(:descendant_records,record,@snapshot['ireps'].to_h { |r|[r['id'],r] })
      return if reason
      states={0=>{}};queue=[0];changes=0
      while (at=queue.shift)
        input=states.fetch(at); output=input.dup; row=rows[at];op=row['op'];a,b=row['args']
        aliases=input.select { |_,v|v.equal?(sequence) }.keys
        if FreshArrayHashcatNameFlow.send(:capture_census_conflict,record,descendants,aliases.select { |r|r<record['nlocals'] })
          output.clear
        elsif op=='ENTER'
          output={1=>sequence}
        elsif op=='MOVE'
          output.delete(a);output[a]=input[b] if input.key?(b)
        elsif %w[SEND0 SEND].include?(op) && (op=='SEND0' || row['args'][2]==0) &&
            record['symbols'][b]=='any?' && input[a].equal?(sequence) && sequence.empty? && @query.supported?
          output[a]=false
        elsif op=='SSEND0' && record['symbols'][b]=='block_given?' && current_block_query_bound==true
          output.delete(a)
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          if effect.local_normal?
            effect.writes.each { |r|output.delete(r) }
          else
            # Unknown calls, writes, conversions, exposure and frame publication
            # revoke both private contents and snapshot lookup assumptions.
            output.clear
          end
        end
        edges=successors[at]
        if %w[JMPNOT JMPIF].include?(op) && input[a]==false
          fall=at+1;edges=edges.select { |n|op=='JMPNOT' ? n!=fall : n==fall }
        end
        edges.each do |dest|
          old=states[dest];merged=old ? old.select { |r,v|output.key?(r) && output[r]==v } : output.dup
          next if old==merged
          states[dest]=merged;queue<<dest unless queue.include?(dest)
          return if (changes+=1)>[rows.length*12,4096].max
        end
      end
      queries=states.filter_map do |index,state|
        row=rows[index]
        index if %w[SEND0 SEND].include?(row['op']) &&
          (row['op']=='SEND0' || row['args'][2]==0) && record['symbols'][row['args'][1]]=='any?' &&
          state[row['args'][0]].equal?(sequence) && sequence.empty? && @query.supported?
      end
      {'normal_reachable_indices'=>states.keys.sort,'empty_query_indices'=>queries,
        'sequence'=>sequence.to_h,'private_sequence_sites'=>states.transform_values { |state|state.filter_map { |r,v|r if v.equal?(sequence) } },
        'scope'=>'private fresh rest Array; shipped empty any?/each path; no unproved nonempty include effects'}
    rescue StandardError, SystemStackError
      nil
    end
  end
end
