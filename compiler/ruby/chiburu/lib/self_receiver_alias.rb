# frozen_string_literal: true
require_relative 'callable_body_closure'
require_relative 'opcode_register_effects'
require 'set'
module ChiburuPrototype
  # Identity of frame self, not snapshot heap contents. Meet all CFG paths;
  # callbacks/unknown effects discard aliases, and captured frames/handlers
  # are deliberately unsupported. No observed branch is removed.
  class SelfReceiverAlias
    def initialize(snapshot)
      @records=snapshot.fetch('ireps').to_h{|r|[r['id'],r]}
      @cfg=CallableBodyClosure.new(snapshot)
    end
    def at?(record,index,register)
      return false unless @records[record['id']].equal?(record)
      states=analyze(record)
      states && states[index]&.include?(register) || false
    end
    def analyze(record)
      return {} unless record['children']==[] && record['catch_handlers']==[]
      body=@cfg.analyze_record(record);return {} unless body.complete?
      rows=record.fetch('instructions');nregs=record['nregs']
      return {} unless nregs.is_a?(Integer) && nregs.between?(1,65_535)
      by_pc=rows.each_with_index.to_h{|r,i|[r.fetch('pc'),i]};by_pc[record.fetch('ilen')]=rows.length
      states={0=>Set[0]};queue=[0];steps=0
      until queue.empty?
        at=queue.shift;next if at>=rows.length
        return {} if (steps+=1)>100_000
        row=rows[at];a,b=row.fetch('args');out=states.fetch(at).dup
        case row.fetch('op')
        when 'LOADSELF'
          return {} unless a.is_a?(Integer) && a.between?(0,nregs-1)
          out.add(a)
        when 'MOVE'
          return {} unless [a,b].all?{|r|r.is_a?(Integer) && r.between?(0,nregs-1)}
          source=out.include?(b);out.delete(a);out.add(a) if source
        when 'JMP','JMPIF','JMPNOT','JMPNIL','NOP'
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          if effect.local_normal?
            effect.writes.each{|r|out.delete(r)}
          else
            out.clear
          end
        end
        edges=@cfg.send(:successors,record,at,by_pc)
        return {} if edges[:error]
        edges.fetch(:indices).each do |dest|
          joined=states.key?(dest) ? states[dest]&out : out.dup
          if states[dest]!=joined
            states[dest]=joined;queue << dest unless queue.include?(dest)
          end
        end
      end
      states.transform_values{|v|v.freeze}.freeze
    rescue StandardError, SystemStackError
      {}
    end
  end
end
