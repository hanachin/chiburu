# frozen_string_literal: true
module ChiburuPrototype
  module GuestScalarConstants
    def capture_scalar_constant(record, ins, name, value)
      scalar = value.nil? || value.equal?(true) || value.equal?(false)
      conflict = @classes.key?(name) || @rite.records.any?{|r|r[:instructions].any?{|i|i[:op]=='CLASS' && r[:symbols][i[:args][1]]==name}}
      unsupported(record, ins, 'only root Boolean/nil constants without class bindings are supported') unless record[:id]==0 && scalar && !conflict
      @scalar_constants[name]=value
    end
    def captured_guest_constant(record, ins, name)
      return @scalar_constants.fetch(name) if @scalar_constants.key?(name)
      root_constants=@classes.dig('Object','constants') || {}
      return root_constants[name] if root_constants.key?(name)
      # A missing lexical constant is a Ruby NameError. Keeping this in the
      # guest exception channel makes ordinary rescue clauses work in both
      # initialization and request execution.
      definition_name_error("uninitialized constant #{name}",name)
    end
    def snapshot
      data=super
      data['scalar_constants']=@scalar_constants.dup unless @scalar_constants.empty?
      data
    end
  end
  GuestVM.prepend(GuestScalarConstants)
end
