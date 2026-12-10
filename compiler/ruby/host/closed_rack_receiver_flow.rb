# frozen_string_literal: true
require_relative '../chiburu/lib/constructor_receiver_flow'
module ChiburuWIT
  # Reuse the existing CFG, register transfer, handler-prefix and callback
  # invalidation rules. No RBS return, constant or entry-type assumption is
  # enabled here. All mapping contexts are joined; facts are candidates and
  # need the enclosing closed-domain and final native checks for deletion.
  class ClosedRackReceiverFlow < ChiburuPrototype::ConstructorReceiverFlow
    C=ChiburuPrototype
    RECEIVER_A=%w[SETIDX ADD ADDI ADDILV SUB SUBI SUBILV MUL DIV EQ LT LE GT GE].freeze
    INTEGER_IMMEDIATE=%w[ADDI ADDILV SUBI SUBILV].freeze
    attr_reader :implicit_receivers
    def initialize(snapshot, **options)
      super(snapshot,**options)
      @implicit_receivers={}
    end
    def self.scoped(snapshot)
      flow=new(snapshot,source_profile:C::FactEffects.source_profile,runtime_bound:true)
      flow.send(:bind_owned_census!)
      flow
    end
    def prepare_contexts(snapshot)
      @context_resolver=C::ReceiverDispatchContext.new(snapshot)
      @mappings=(snapshot.fetch('core_methods').to_a+snapshot.fetch('methods').to_a).uniq.group_by(&:last)
      @fixed_ids=snapshot.fetch('core_fixed_definitions',{}).values.map{|r|r.fetch('id')}
      @lexical_parent={}
      snapshot.fetch('ireps').each do |r|
        r.fetch('instructions').each do |i|
          next unless %w[BLOCK LAMBDA].include?(i['op'])
          child=r.fetch('children')[i.fetch('args')[1]]
          @lexical_parent[child]=r['id'] if child
        end
      end
      @self_types={};@site_facts={};@summaries=[]
      self
    end
    def entry_type(id,seen=[])
      return @self_types[id] if @self_types.key?(id)
      return nil if seen.include?(id) || @fixed_ids.include?(id)
      mappings=@mappings[id]
      if mappings && !mappings.empty?
        classes=mappings.map do |key,_|
          @context_resolver.nominal_receiver_classes(@context_resolver.for_mapping(key))
        end
        return @self_types[id]=nil if classes.any?(&:nil?)
        names=classes.flatten.uniq
        return @self_types[id]=C::InstanceType.new(alternatives:names.map{|n|{'name'=>n,'args'=>[]}})
      end
      @self_types[id]=@lexical_parent[id] && entry_type(@lexical_parent[id],seen+[id])
    rescue ArgumentError
      @self_types[id]=nil
    end
    def facts(id)
      return @site_facts[id] if @site_facts.key?(id)
      type=entry_type(id)
      seed=type ? Fact.top(reason:'union of every mapping ancestry for this body').with_instance_type(type) : Fact.top
      result=analyze_irep(id,self_fact:seed,constants_stable:false,preserve_classref_locals:true)
      sites={}
      if result.complete?
        Array(result.dispatch_sites).each{|s|sites[s.fetch('site').fetch('pc')]=s.fetch('receiver_fact')}
        @implicit_receivers.each{|(irep,pc),fact|sites[pc]=fact if irep==id}
      end
      @summaries<<{'irep'=>id,'entry_type'=>type&.to_h,'complete'=>result.complete?,
        'reason'=>result.fallback_reason,'known_sites'=>sites.count{|_,f|f.instance_type}}
      @site_facts[id]=sites
    end
    def owners(id,pc)
      fact=facts(id)[pc]
      return unless fact&.instance_type
      bound=@context_resolver.for_instance_type(fact.instance_type)
      @context_resolver.possible_lookup_owners(bound)
    end
    def summary = {'backend'=>'existing ConstructorReceiverFlow CFG and callback invalidation',
      'scope'=>'all mapping ancestry contexts per body; lexical block self; no constant/RBS return assumptions',
      'methods'=>@summaries,'deletion_authority'=>false}
    private
    def current_setupvar_census
      @owned_census=super
    end
    def bind_owned_census!
      # The superclass just computed this exact census for its private record
      # index. Reuse that owned result instead of building a second analyzer.
      targets,complete=@owned_census
      @setupvar_targets_complete=complete && targets.equal?(@setupvar_targets) && valid_setupvar_targets?(targets)
      @self_fact_survives_callbacks=@runtime_source_profile_verified && @setupvar_targets_complete && snapshot_contains_no_published_frame?
    end
    def transfer(record,instruction,state,constants_stable:)
      if RECEIVER_A.include?(instruction['op']) || %w[GETIDX GETIDX0].include?(instruction['op'])
        key=[record.fetch('id'),instruction.fetch('pc')]
        register=%w[GETIDX GETIDX0].include?(instruction['op']) ? C::ClosureValues.index_read_operands(instruction['op'],instruction.fetch('args')).fetch(:receiver) : instruction.fetch('args').fetch(0)
        value=state.fetch(register){Fact.top}
        @implicit_receivers[key]=@implicit_receivers.key?(key) ? @implicit_receivers[key].join(value) : value
      end
      output=super
      # The checked Rack domain rejects Integer method replacement. Only
      # these immediate native operations preserve Integer on normal return.
      a=instruction.fetch('args')[0]
      if @context_resolver && INTEGER_IMMEDIATE.include?(instruction['op']) && state[a]&.instance_type&.names==['Integer']
        output[a]=Fact.definitely_not_classref.with_instance_type(C::InstanceType.nominal('Integer'))
      end
      output
    end
  end
end
