# frozen_string_literal: true
require_relative 'analysis_demand_sites'
require_relative 'entry_predicate_semantics'
require_relative 'block_argument_flow'
module ChiburuPrototype
  # Closed RBS keyword names constrain a fresh keyword-rest Hash. The native
  # each protocol is a separate source/lookup premise, never an RBS effect.
  class RbsKeywordYieldRelation
    HASH=Object.new.freeze
    def initialize(snapshot,types:)
      @s=snapshot;@types=types;@cfg=CallableBodyClosure.new(snapshot)
      @operands=BlockArgumentFlow.new(snapshot)
      @semantics=EntryPredicateSemantics.new(snapshot,types:types)
    end
    def prove(record:,mappings:,ordinary_method_entry:,runtime_bound:)
      return [] if AnalysisDemandSites.query(record,ops:%w[SENDB],selectors:%w[each]).empty?
      return [] unless runtime_bound==true && ordinary_method_entry==true && valid?(record)
      domains=mappings.map { |m|@types.finite_keyword_names(m) }
      return [] if domains.empty? || !domains.all?
      names=domains.flatten.uniq.sort
      return [] unless names.length.between?(1,16) && native_each?
      spec=ClosureValues::PositionalEntry.decode(record['instructions'][0]['args'][0])
      # The supported fresh **rest slot follows fixed/optional positional slots.
      return [] unless spec.values_at(:rest,:post,:keywords,:keyword_rest,:no_block)==[0,0,0,1,0]
      slot=1+spec[:required]+spec[:optional]
      return [] unless slot<record['nlocals']
      rows=record['instructions'];by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      states={0=>{}};queue=[0];steps=0
      while (i=queue.shift)
        return [] if (steps+=1)>4096
        row=rows[i];a,b,c=row['args'];out=states[i].dup
        case row['op']
        when 'ENTER' then out={slot=>HASH}
        when 'MOVE' then out.delete(a);out[a]=states[i][b] if states[i].key?(b)
        when 'BLOCK' then out[a]=[:block,row['pc'],record['children'][b]].freeze
        when 'SENDB'
          out={}
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          if %w[JMP JMPIF JMPNOT JMPNIL NOP].include?(row['op'])
          elsif effect.local_normal?
            effect.writes.each { |r|out.delete(r) }
          else
            out={}
          end
        end
        edge=@cfg.send(:successors,record,i,by_pc);return [] if edge[:error]
        edge[:indices].each do |dest|
          return [] if dest==0
          merged=states.key?(dest) ? states[dest].select { |k,v|out[k]==v } : out.dup
          if states[dest]!=merged
            states[dest]=merged;queue<<dest unless queue.include?(dest)
          end
        end
      end
      # Read only the fixed point, so an unknown predecessor cannot leave a
      # stale optimistic relation recorded during worklist iteration.
      rows.each_with_index.filter_map do |row,i|
        a,b,c=row['args'];state=states[i];next unless state && row['op']=='SENDB' && c==0 && record['symbols'][b]=='each'
        block=state[a+1];next unless state[a].equal?(HASH) && block.is_a?(Array) && block[0]==:block
        previous=rows[i-1];next unless previous && previous['op']=='BLOCK' && previous['pc']==block[1] && previous['args'][0]==a+1
        next if rows[0...i-1].any? { |r|%w[BLOCK LAMBDA METHOD EXEC GETUPVAR SETUPVAR].include?(r['op']) }
        child=@s['ireps'].find { |r|r['id']==block[2] };next unless child && valid?(child)
        child_spec=ClosureValues::PositionalEntry.decode(child['instructions'][0]['args'][0])
        next unless child_spec.values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest,:block,:no_block)==[2,0,0,0,0,0,0,0]
        {'child_irep'=>block[2],'block_pc'=>block[1],'consumer_pc'=>row['pc'],'key_names'=>names,
          'mappings'=>mappings,'relation'=>'closed_keyword_hash_each','values'=>'untyped',
          'effects_inferred_from_rbs'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
      end
    rescue StandardError, SystemStackError
      []
    end
    def native_each?
      %w[each keys values size].all? { |s|native?('Hash',s) } && native?('Proc','call')
    end
    def native?(owner,selector)
      return false unless @s.dig('classes',owner,'builtin')==true
      domain=@semantics.send(:owners,owner)
      domain && @semantics.send(:clean?,domain,selector) && @semantics.send(:rows,domain,selector).empty?
    end
    def valid?(record)
      record && record['catch_handlers']==[] && record['instructions'].first&.dig('op')=='ENTER' &&
        record['instructions'].count { |r|r['op']=='ENTER' }==1 &&
        record['instructions'].none? { |r|r.key?('core_fixed') || r.key?('core_operation') } &&
        @cfg.analyze_record(record).complete? && @operands.send(:validate_frame,record)[:valid] &&
        @operands.send(:entry_shape,record)[:valid] &&
        @operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
    end
  end
end
