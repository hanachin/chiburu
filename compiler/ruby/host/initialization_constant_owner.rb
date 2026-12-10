# frozen_string_literal: true

module ChiburuWIT
  module InitializationConstantOwner
    def definition_execute_class(child, receiver)
      owner = obj(receiver).fetch('name')
      @record_nesting[child] = [owner] + @record_nesting.fetch(@execution_ids.last, [])
      execute(child, receiver, [])
    end

    # A constant assigned inside `class << object` belongs to that singleton
    # class. Class variables have different rules; keep their owner unchanged.
    def definition_constant(name, value)
      definition_constant_set(definition_owner, name, value)
    end
  end
end

ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuWIT::InitializationConstantOwner)
