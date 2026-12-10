# frozen_string_literal: true
require_relative 'closed_rack_normal_flow'
module ChiburuWIT
  # Candidate analysis only. Join every visit before deciding; never mistake
  # the first worklist visit or a handler-free prefix for a whole-body proof.
  class RubyBranchDemand < ClosedRackNormalFlow
    BRANCHES=%w[JMPIF JMPNOT JMPNIL].freeze
    # Object/BasicObject and arbitrary nominal supertypes cannot prove truth.
    PRIMITIVES=%w[NilClass FalseClass TrueClass Integer Float String Symbol Array Hash Range Proc].freeze
    attr_reader :branch_inputs, :guard_inputs
    def initialize(snapshot, **options)
      super
      @branch_inputs={};@guard_inputs={};@snapshot_for_branches=snapshot
    end
    def self.taken(op,fact)
      names=fact&.instance_type&.names
      return nil unless names && !names.empty? && (names-PRIMITIVES).empty?
      answers=names.map do |name|
        case op
        when 'JMPNIL' then name=='NilClass'
        when 'JMPIF' then !%w[NilClass FalseClass].include?(name)
        when 'JMPNOT' then %w[NilClass FalseClass].include?(name)
        else return nil
        end
      end.uniq
      answers.length==1 ? answers.first : nil
    end
    def report(ids)
      ids.each{|id|facts(id)}
      statuses=summary.fetch('methods').to_h{|row|[row['irep'],row]}
      records=@snapshot_for_branches.fetch('ireps').to_h{|r|[r['id'],r]}
      rows=ids.flat_map do |id|
        r=records.fetch(id)
        r.fetch('instructions').filter_map do |ins|
          next unless BRANCHES.include?(ins['op'])
          fact=@branch_inputs[[id,ins['pc']]]
          complete=statuses.fetch(id).fetch('complete') && r.fetch('catch_handlers').empty?
          choice=complete ? self.class.taken(ins['op'],fact) : nil
          {'irep'=>id,'pc'=>ins['pc'],'op'=>ins['op'],'whole_body_complete'=>complete,
           'condition_fact'=>fact&.to_h,'taken'=>choice,
           'reason'=>!complete ? 'incomplete whole-body CFG' : choice.nil? ? 'condition unknown or mixed' : 'uniform primitive truth value'}
        end
      end
      {'schema'=>'ruby-branch-demand-v1','deletion_authority'=>false,
       'retained_ireps'=>ids.sort,'branch_count'=>rows.size,
       'candidate_count'=>rows.count{|r|!r['taken'].nil?},'branches'=>rows,
       'guard_inputs'=>@guard_inputs.map{|(id,pc),facts|{'irep'=>id,'pc'=>pc,'receiver'=>facts[0].to_h,'argument'=>facts[1].to_h}},
       'flow'=>summary}
    end
    private
    def transfer(record,ins,state,constants_stable:)
      key=[record.fetch('id'),ins.fetch('pc')]
      if BRANCHES.include?(ins['op'])
        fact=state.fetch(ins.fetch('args').fetch(0))
        @branch_inputs[key]=@branch_inputs.key?(key) ? @branch_inputs[key].join(fact) : fact
      elsif %w[SEND SEND0 SSEND SSEND0].include?(ins['op']) &&
          %w[is_a? kind_of? instance_of? nil? !].include?(record.fetch('symbols')[ins.fetch('args')[1]])
        reg=ins['op'].start_with?('SSEND') ? 0 : ins['args'][0]
        facts=[state.fetch(reg),state.fetch(ins['args'][0]+1){Fact.top}]
        @guard_inputs[key]=@guard_inputs.key?(key) ? @guard_inputs[key].zip(facts).map{|a,b|a.join(b)} : facts
      end
      super
    end
  end
end
