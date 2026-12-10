# frozen_string_literal: true
require_relative 'runtime_state'
require_relative 'initialization_projection'
module ChiburuPrototype
 module RubyIR
  module InitializationState
   include InitializationProjection
   attr_reader :runtime_state
   def initialize(bytes)
    @runtime_state=RuntimeState.new(self)
    @runtime_state.edit(:initialize) { super }
   end
   def execute(*args,**kwargs,&block)
    return super if runtime_state.active?
    runtime_state.edit(:execute) { super }
   end
   def run_initialization
    runtime_state.edit(:run_initialization) { super }
   end
   def install_core(bytes)
    runtime_state.edit(:install_core) { super }
   end
   def configure_source_loader(*args)
    runtime_state.edit(:configure_loader) { super }
   end
   def configure_guest_environment(*args)
    runtime_state.edit(:configure_environment) { super }
   end
   def allocate(*args)
    return super if runtime_state.active?
    runtime_state.edit(:allocate) { super }
   end
   def initializer_api_slot(record,value)
    runtime_state.edit(:capture_slot,nested:true) do
     frame=@initializer_frames.last
     raise Unsupported,'Proc API requires a guest activation' unless frame && frame[:id]==record[:id]
     raise Invalid,'capture slot record is not owned by this IR' unless @rite.records.fetch(record[:id]).equal?(record)
     slot=record[:nregs];record[:nregs]+=1;record[:nlocals]=record[:nregs]
     record[:local_names] ||= [];record[:local_names]<<nil while record[:local_names].length<record[:nlocals]-1
     obj(frame[:env])['cells']<<[slot,allocate('Cell','value'=>value)]
     @initializer_capture_slots=nil
     slot
    end
   end
   # The mutable image lives only until publication. No snapshot serializer or
   # parser is called on this path, including loader metadata and generated code.
   def initialization_image(plan:nil,bundle_digest:nil)
    runtime_state.edit(:publish_image) do
     image=project_init_apis
     if plan
      image['source_loader']['plan']=plan
      image['source_loader']['bundle_digest']=bundle_digest
     end
     image
    end
   end
   def to_program(previous:nil,**options)
    initialization_image(**options).publish(previous:previous)
   end
   # Named nested edits retain loader/eval failure boundaries even when the
   # surrounding initialization rescues the guest exception and continues.
   %i[guest_eval source_loader_require source_loader_load source_loader_autoload source_autoload_fire].each do |name|
    define_method(name) do |*args,**kwargs,&block|
     runtime_state.edit(name,nested:true) { super(*args,**kwargs,&block) }
    end
    private name
   end
   # Explicit compatibility output boundary. Normal capture uses the image.
   def snapshot
    to_program.snapshot
   end
  end
 end
end
