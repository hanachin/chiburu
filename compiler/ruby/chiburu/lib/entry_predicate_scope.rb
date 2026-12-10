# frozen_string_literal: true
require_relative 'entry_predicate_semantics'
require_relative 'positional_sequence'
require_relative 'block_argument_flow'
require_relative 'opcode_register_effects'
module ChiburuPrototype
  # Context-local scalar interpretation. A fresh rest Array carries length,
  # not inferred element types. Unknown callbacks revoke lookup stability too.
  class EntryPredicateScope
    STABLE=Object.new.freeze
    ArrayValue=Struct.new(:length)
    COMPARISONS={'EQ'=>'==','LT'=>'<','LE'=>'<=','GT'=>'>','GE'=>'>='}.freeze
    def initialize(snapshot,types: RbsTypeContracts.builtin)
      @cfg=CallableBodyClosure.new(snapshot); @operands=BlockArgumentFlow.new(snapshot)
      @semantics=EntryPredicateSemantics.new(snapshot,types:types)
    end
    def prove(record:,context:,block_presence:,indices:,ordinary_method_entry:,runtime_bound:)
      return unless ordinary_method_entry==true && runtime_bound==true && record['catch_handlers']==[]
      sequence=PositionalSequence.from_context(context)
      return unless sequence && !sequence.length.nil? && context['keywords']=='none'
      rows=record['instructions']; first=rows&.first
      return unless first && first['op']=='ENTER'
      spec=ClosureValues::PositionalEntry.decode(first['args'][0])
      return unless spec.values_at(:required,:optional,:rest,:post,:keywords,:keyword_rest)==[0,0,1,0,0,0] &&
        rows.count { |r| r['op']=='ENTER' }==1 && !rows.any? { |r|r.key?('core_fixed') || r.key?('core_operation') }
      return unless @cfg.analyze_record(record).complete? && @operands.send(:validate_frame,record)[:valid] &&
        @operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      return unless @operands.send(:entry_shape,record)[:valid] && record['nlocals']>1
      return unless indices.is_a?(Array) && indices.include?(0)
      by_pc=rows.each_with_index.to_h { |r,i| [r['pc'],i] };by_pc[record['ilen']]=rows.length
      edges=rows.each_index.to_h do |i|
        e=@cfg.send(:successors,record,i,by_pc); return if e[:error] || e[:indices].include?(0)
        [i,e[:indices].select { |dest|indices.include?(dest) }]
      end
      rest=ArrayValue.new(sequence.length).freeze
      seed={STABLE=>true,1=>rest}
      if spec[:block]==1 && %w[known_nil known_non_nil].include?(block_presence)
        seed[2]=block_presence=='known_nil' ? :nil_block : :proc_block
      end
      states={0=>{}};queue=[0];changes=0
      while (at=queue.shift)
        input=states.fetch(at);out=input.dup;row=rows[at];op=row['op'];a,b,c=row['args']
        if op=='ENTER'
          out=seed.dup
        elsif op=='MOVE'
          out.delete(a);out[a]=input[b] if input.key?(b)
        elsif op.match?(/\ALOADI(?:__1|_[0-7]|8|16|32|NEG)\z/)
          if %w[LOADI8 LOADINEG LOADI16 LOADI32].include?(op)
            return unless b.is_a?(Integer) && b.between?(0,65535) &&
              (op!='LOADI32' || c.is_a?(Integer) && c.between?(0,65535))
          end
          value=if op=='LOADI__1' then -1
          elsif op.match?(/\ALOADI_[0-7]\z/) then op[-1].to_i
          elsif op=='LOADINEG' then -b
          elsif op=='LOADI16' then b>=32768 ? b-65536 : b
          elsif op=='LOADI32'
            bits=(b<<16)|c; bits>=2147483648 ? bits-4294967296 : bits
          else b end
          out[a]=value
        elsif %w[LOADNIL LOADTRUE LOADFALSE].include?(op)
          out[a]=op=='LOADNIL' ? :nil_block : op=='LOADTRUE'
        elsif %w[JMP JMPIF JMPNOT JMPNIL NOP DEBUG].include?(op)
          # Conditions read an intrinsic truth value; they dispatch no method.
        elsif %w[SEND0 SEND].include?(op) && (op=='SEND0' || c==0) && input[STABLE]
          selector=record['symbols'][b]; value=input[a]
          if value.is_a?(ArrayValue) && @semantics.array_query?(selector)
            out=before_call(input,a,record['nlocals']);out[a]=selector=='empty?' ? value.length.zero? : value.length
          elsif selector=='!' && @semantics.block_not?(value)
            out=before_call(input,a,record['nlocals']);out[a]=value==:nil_block
          else
            out={}
          end
        elsif COMPARISONS.key?(op) && input[STABLE] && input[a].is_a?(Integer) && input[a+1].is_a?(Integer) &&
            @semantics.integer_comparison?(COMPARISONS[op])
          out=before_call(input,a,record['nlocals']);out[a]=input[a].public_send(COMPARISONS[op],input[a+1])
        elsif %w[GETUPVAR SETUPVAR BLOCK LAMBDA METHOD EXEC].include?(op)
          # A created closure can expose or replace the current frame's locals.
          out={}
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          if effect.local_normal?
            effect.writes.each { |reg|out.delete(reg) }
          else
            out={}
          end
        end
        destinations=edges[at]
        if %w[JMPIF JMPNOT JMPNIL].include?(op) && input.key?(a)
          value=input[a]
          truth=!(value==false || value==:nil_block)
          take=op=='JMPNIL' ? value==:nil_block : op=='JMPIF' ? truth : !truth
          target=by_pc[@cfg.send(:branch_target_pc,record,at,row['args'][1])]
          destinations=destinations.select { |dest| dest==(take ? target : at+1) }
        end
        destinations.each do |dest|
          old=states[dest];merged=old ? old.select { |reg,v|out.key?(reg) && out[reg]==v } : out.dup
          next if old==merged
          states[dest]=merged;queue<<dest unless queue.include?(dest)
          return if (changes+=1)>[rows.length*16,4096].max
        end
      end
      pruned=indices-states.keys
      return if pruned.empty?
      branches=states.filter_map do |index,state|
        row=rows[index]
        {'pc'=>row['pc'],'value'=>manifest(state[row['args'][0]])} if
          %w[JMPIF JMPNOT JMPNIL].include?(row['op']) && state.key?(row['args'][0])
      end
      {'normal_reachable_indices'=>states.keys.sort,'pruned_pcs'=>pruned.map { |i|rows[i]['pc'] },
        'branch_values'=>branches,'argument_count'=>sequence.length,'block_presence'=>block_presence,
        'scope'=>'source-bound native scalar predicates on context-local entry values',
        'effects_inferred_from_rbs'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError, SystemStackError
      nil
    end
    private
    def before_call(state,a,nlocals) = state.select { |reg,_|reg.equal?(STABLE) || reg<a && reg<nlocals }
    def manifest(value) = value.is_a?(ArrayValue) ? {'array_length'=>value.length} : value
  end
end
