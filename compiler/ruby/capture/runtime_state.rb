# frozen_string_literal: true
require_relative 'runtime_functions'
module ChiburuPrototype
 module RubyIR
  # Mutable initialization IR. The interpreter borrows these tables; no
  # analysis may observe a live edit. A transaction invalidates every domain
  # before execution, including writes made by inherited guest helpers.
  # This is coarse invalidation, not a per-write journal or deletion proof.
  class RuntimeState
   DOMAINS=%w[functions heap classes methods constants globals loader closures metadata].freeze
   attr_reader :revision,:edits,:tables
   def initialize(vm)
    @vm=vm;@revision=0;@depth=0;@edits=[];@tables={}
   end
   def active?; @depth>0; end
   def edit(kind, nested:false)
    return yield if active? && !nested
    outer=!active?
    @revision+=1;@depth+=1
    event={'revision'=>@revision,'kind'=>kind.to_s,'invalidates'=>DOMAINS,'status'=>'running'}
    @edits<<event
    begin
     result=yield
     event['status']='committed';result
    rescue Exception
     event['status']='interrupted';raise
    ensure
     bind_tables if outer
     event.freeze;@depth-=1
    end
   end
   def bind_tables
    @vm.instance_variables.each do |name|
     next if %i[@runtime_state @runtime_functions].include?(name)
     @tables[name]=@vm.instance_variable_get(name)
    end
    @tables[:@records]=@vm.rite.records if @vm.rite
   end
   def records; @tables.fetch(:@records); end
   def heap; @tables.fetch(:@heap); end
   def classes; @tables.fetch(:@classes); end
   def methods; @tables.fetch(:@methods); end
   def stable_revision
    raise Invalid,'initialization IR is being edited' if active?
    @revision
   end
   def validate_revision!(token)
    raise Invalid,'stale initialization IR revision' unless stable_revision==token
    true
   end
   def summary
    {'state_edits'=>edits.dup,'revision'=>stable_revision,
     'invalidation_granularity'=>'all runtime domains per outer execution/configuration/publication edit',
     'complete_mutation_tracking'=>false,
     'execution_boundary_coverage'=>true,'deletion_authority'=>false}
   end
  end
 end
end
