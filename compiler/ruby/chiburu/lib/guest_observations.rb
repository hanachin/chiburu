# frozen_string_literal: true
module ChiburuPrototype
  # Advisory Phase-1 evidence. Never used as a closed Phase-2 target set.
  module GuestObservations
    def call_observations
      Marshal.load(Marshal.dump(@call_observations || []))
    end
    def run_initialization
      @observation_phase='initialization'
      super
    ensure
      @observation_phase='post_capture'
    end
    def dispatch(receiver,name,arguments,record,ins,**options)
      object=receiver.is_a?(Hash) && receiver.key?('ref') ? obj(receiver) : nil
      owner=if object
        object['class'] || object['name'] || (object['kind']=='Closure' ? 'Proc' : object['kind'])
      elsif receiver.is_a?(Integer);'Integer'
      elsif receiver.nil?;'NilClass'
      elsif receiver==true;'TrueClass'
      elsif receiver==false;'FalseClass';end
      row={'phase'=>@observation_phase||'initialization','caller_irep'=>record[:id],'pc'=>ins[:pc],'receiver_class'=>owner,'receiver_kind'=>object && object['kind'],'receiver_object_id'=>object && object['id'],'method'=>name,'resolved_ireps'=>[],'evidence'=>'observed concrete dispatch; advisory only'}
      (@call_observations||=[])<<row
      (@observation_stack||=[])<<row
      super(receiver,name,arguments,record,ins,**options)
    ensure
      @observation_stack.pop if row && @observation_stack
    end
    def execute(irep_id,self_value,arguments,**options)
      row=@observation_stack&.last
      row['resolved_ireps']<<irep_id if row && !row['resolved_ireps'].include?(irep_id)
      super
    end
  end
  GuestVM.prepend(GuestObservations)
end
