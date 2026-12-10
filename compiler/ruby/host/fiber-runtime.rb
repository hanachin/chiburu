# frozen_string_literal: true
module ChiburuWIT
  # A request runs on the guest's root fiber. Restore its identity if the
  # initialized heap contains it, or create it lazily in the request instance.
  module FiberRuntime
    def request_fiber_class
      fiber=@snapshot.dig('classes','Fiber')
      fiber && fiber['builtin'] && Array(fiber['native_methods']).include?('current') &&
        @symbol_ids.key?('current') ? fiber.fetch('id') : nil
    end

    def native_generic_vm_send
      section=super
      fields=request_fiber_fields
      fields.empty? ? section : IR::AssemblyCatalog.section(section.checked_fields+fields)
    end

    def request_fiber_fields
      return [] unless request_fiber_class
      saved=@snapshot.fetch('objects').select{|obj|obj['guest_fiber_current']==true}
      if saved.length>1 || saved.any?{|obj|obj['kind']!='Instance' || obj['class']!='Fiber' || obj['singleton_class']}
        raise ChiburuPrototype::Unsupported, 'invalid saved current Fiber'
      end
      offset=saved.empty? ? 0 : @restored.offsets.fetch(saved.first.fetch('id'))
      [IR::AssemblyField.new(:global,IR::Global.new(id:'wit_current_fiber',type: :i64,mutable:true,value:offset))]
    end

    def builtins_ir
      base=super
      return base unless (fiber=request_fiber_class)
      ir=WireIR
      selector=ir.n(:i32_eq,children:[ir.get('name'),ir.c(@symbol_ids.fetch('current'))])
      class_ref=ir.n(:i32_eq,children:[ir.get('kind'),ir.c(11)])
      exact=ir.n(:i32_eq,children:[ir.load(ir.get('p'),32),ir.c(fiber)])
      root=ir.n(:global_get,'wit_current_fiber')
      body=[
        ir.branch(ir.get('argc'),[ir.ret(ir.c(1),ir.call('vm_error',ir.c(argument_error_class)),ir.c64(0))]),
        ir.branch(ir.n(:i64_eqz,children:[root]),[ir.n(:global_set,'wit_current_fiber',
          children:[ir.call('vm_instance',ir.c(fiber))])]),
        ir.ret(ir.c(0),root,ir.c64(0))
      ]
      [ir.branch(ir.n(:i32_and,children:[selector,class_ref]),[ir.branch(exact,body)])]+base
    end
  end
end
