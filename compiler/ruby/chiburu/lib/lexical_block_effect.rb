# frozen_string_literal: true
require_relative 'block_argument_flow'
require_relative 'opcode_register_effects'
module ChiburuPrototype
  # Effect proof for a PRIVATE literal callback, not for an arbitrary Proc.
  # The caller must prove its closure descriptor has no other accessible alias.
  # Normal calls receive no incoming block unless explicitly forwarded. The
  # authenticated VM/frame contracts are required by the caller of this pass.
  class LexicalBlockEffect
    def initialize(snapshot)
      @s=snapshot;@cfg=CallableBodyClosure.new(snapshot);@operands=BlockArgumentFlow.new(snapshot)
    end
    def prove(record, sealed_call:, super_proof: nil)
      return unless valid?(record) && sealed_call==true
      spec=ClosureValues::PositionalEntry.decode(record['instructions'][0]['args'][0])
      return unless spec.values_at(:keywords,:keyword_rest,:post,:no_block)==[0,0,0,0]
      # The VM frame reserves this incoming block slot, including implicit &.
      block_slot=1+spec[:required]+spec[:optional]+spec[:rest]
      return unless block_slot<record['nlocals']
      rows=record['instructions'];by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      states={0=>Set[block_slot]};queue=[0];steps=0;invocations=Set.new
      until queue.empty?
        index=queue.shift;next if index>=rows.length
        return if (steps+=1)>10000
        row=rows[index];a,b,c=row['args'];op=row['op'];input=states[index];out=input.dup
        return if row.key?('core_fixed') || (row.key?('core_operation') && row['core_operation']!='__core_hash_has_key')
        case op
        when 'ENTER'
        when 'MOVE'
          out.delete(a);out.add(a) if input.include?(b)
        when 'BLKPUSH'
          return unless (b & 15)==0
          out.add(a)
        when 'ARGARY'
          return unless (b & 15)==0 && ((b>>4)&1)==0
          first=(b>>11)&63;rest=(b>>10)&1;post=(b>>5)&31
          return unless ((1..(first+rest+post)).to_a & input.to_a).empty?
          out.delete(a);out.add(a+1)
        when 'SUPER'
          return unless super_proof && super_proof.call
          count=b&15;kw=(b>>4)&15;return unless kw==0
          words=count==15 ? 1 : count
          return unless ((a+1)..(a+words)).none? { |r|input.include?(r) }
          # Normalized packed SUPER may use the original-argv sentinel and
          # frame block; an explicit block word is otherwise checked here.
          return unless input.include?(a+words+1)
          invocations.add(row['pc']);out.delete_if { |r|r>=a }
        when 'SEND','SEND0','SSEND','SSEND0','SENDB','SSENDB','BLKCALL'
          count=%w[SEND0 SSEND0].include?(op) ? 0 : op=='BLKCALL' ? b : c
          return unless count.is_a?(Integer) && count.between?(0,14)
          selector=op=='BLKCALL' ? 'call' : record['symbols'][b]
          explicit=!op.start_with?('SSEND')
          callback=explicit && input.include?(a)
          block_arg=%w[SENDB SSENDB].include?(op) ? a+count+1 : nil
          return unless (a+1..a+count).none? { |r|input.include?(r) } && (!block_arg || !input.include?(block_arg))
          return if callback && (selector!='call' || block_arg)
          invocations.add(row['pc']) if callback
          out.delete_if { |r|r>=a }
        when 'GETIDX','GETIDX0','SETIDX','EQ','LT','LE','GT','GE','ADD','SUB','MUL','DIV','STRCAT'
          reads=op=='GETIDX0' ? [b] : (a..a+(op=='SETIDX' ? 2 : 1)).to_a
          return unless (reads & input.to_a).empty?
          out.delete_if { |r|r>=a }
        when 'GETIV','GETCONST','GETGV','GETCV','GETSV'
          out.delete(a)
        when 'ARRAY','HASH','ARYCAT'
          reads=op=='ARYCAT' ? [a,a+1] : (a...(a+(op=='HASH' ? b*2 : b))).to_a
          return unless (reads & input.to_a).empty?
          out.delete(a)
        when 'SETIV','SETGV','SETCV','SETSV'
          return if input.include?(a)
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          return unless effect.local_normal?
          # Testing the physical truth of a Proc is not a publication.
          return unless %w[JMPIF JMPNOT JMPNIL].include?(op) || (effect.reads & input.to_a).empty?
          effect.writes.each { |r|out.delete(r) }
        end
        edges=@cfg.send(:successors,record,index,by_pc);return if edges[:error]
        edges[:indices].each do |dest|
          return if dest==0
          merged=states.key?(dest) ? states[dest]|out : out.dup
          if states[dest]!=merged
            states[dest]=merged;queue<<dest unless queue.include?(dest)
          end
        end
      end
      {'irep'=>record['id'],'invocation_pcs'=>invocations.to_a.sort,
        'rule'=>'private literal block called with lexical self or forwarded to proved super',
        'effects_inferred_from_rbs'=>false}
    rescue StandardError, SystemStackError
      nil
    end
    private
    def valid?(r)
      r && r['children']==[] && r['catch_handlers']==[] && @cfg.analyze_record(r).complete? &&
        @operands.send(:validate_frame,r)[:valid] && @operands.send(:entry_shape,r)[:valid] &&
        @operands.send(:validate_operand_tables,r,reject_unmodeled_control_flow:true).nil?
    end
  end
end
