# frozen_string_literal: true
require_relative '../host/compiler_entry'

module ChiburuURIVMOperation
  IR = ChiburuPrototype::ModuleIR
  W = ChiburuWIT::WireIR

  def assemble(gen)
    assembly = super
    snapshot = gen.instance_variable_get(:@snapshot)
    methods = snapshot.fetch('methods')
    selectors = %w[decode_uri_component decode_www_form_component]
    klass = gen.send(:cid, 'URI')
    argument_error = gen.send(:cid, 'ArgumentError')
    raise 'URI operation requires the saved Ruby facade' unless klass.positive? && argument_error.positive? &&
      selectors.all? { |name| methods.key?("SingletonClass:URI##{name}") }
    symbols = gen.instance_variable_get(:@symbol_ids)
    decode, form_decode = selectors.map { |name| symbols.fetch(name) }
    get = ->(name) { W.get(name) }
    ptr = ->(name) { W.n(:i32_wrap_i64, children: [get.call(name)]) }
    op = ->(name, *values) { W.n("i32_#{name}", children: values) }
    push = ->(name) { W.n(:local_set, name) }
    failure = ->(status) { W.ret(W.c(status), W.c(0), W.c(0)) }
    check = ->(condition, status) { W.branch(condition, [failure.call(status)]) }

    input = ptr.call('input')
    selector = W.n(:select, children: [W.c(form_decode), W.c(decode), get.call('form')])
    source_end = W.n(:i64_add, children: %w[p length].map { |name| W.n(:i64_extend_i32_u, children: [get.call(name)]) })
    memory_end = W.n(:i64_shl, children: [W.n(:i64_extend_i32_u, children: [W.n(:memory_size)]), W.c64(16)])
    body = [
      check.call(W.n(:i64_gt_u, children: [source_end, memory_end]), 1),
      check.call(op.call(:gt_u, get.call('length'), W.c(1048576)), 1),
      W.set('input', W.call('string_copy', get.call('p'), get.call('length'))),
      # The AOT caller has already checked the input encoding. The facade
      # receives bytes and performs its normal percent escape validation.
      W.n(:i32_store, 4, 4, children: [input, op.call(:or, op.call(:and, W.load(input, 4), W.c(-13)), W.c(4))]),
      W.set('argv', W.call('alloc', W.c(8))),
      W.n(:i64_store, 0, 8, children: [get.call('argv'), get.call('input')]),
      W.call('vm_send', W.call('vm_class_value', W.c(klass)), selector, get.call('argv'), W.c(1), W.c(0), W.c64(0)),
      W.n(:drop), push.call('value'), push.call('status'),
      W.branch(get.call('status'), [
        check.call(op.call(:ne, get.call('status'), W.c(1)), 1),
        check.call(op.call(:ne, W.call('vm_kind', get.call('value')), W.c(7)), 1),
        W.branch(op.call(:eq, W.call('vm_class', get.call('value')), W.c(argument_error)), [failure.call(2)]),
        failure.call(1)
      ]),
      check.call(op.call(:ne, W.call('vm_kind', get.call('value')), W.c(1)), 1),
      W.c(0), W.call('vm_string_data', get.call('value')), W.load(ptr.call('value'), 32)
    ]
    helper = W.function('returning_uri_decode', [['p','i32'], ['length','i32'], ['form','i32']], %w[i32 i32 i32],
      [['input','i64'], ['argv','i32'], ['value','i64'], ['status','i32']], body, ['returning_uri_decode'])
    # This image is only an operation provider. Preserve the remaining
    # canonical assembly and remove the Rack entry export.
    fields = assembly.fields.map do |field|
      if field.style == :native && field.definition&.id == 'wit_entry'
        IR::AssemblyField.new(:native, field.value.merge('exports' => []))
      else
        field
      end
    end
    IR::Assembly.new(fields + [helper])
  end
end
