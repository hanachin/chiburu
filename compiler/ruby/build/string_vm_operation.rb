# frozen_string_literal: true
require_relative '../host/compiler_entry'

module ChiburuStringVMOperation
  IR = ChiburuPrototype::ModuleIR
  W = ChiburuWIT::WireIR

  def assemble(gen)
    assembly = super
    snapshot = gen.instance_variable_get(:@snapshot)
    raise 'String operation requires the saved Ruby body' unless snapshot.fetch('methods').key?('String#swapcase')
    selector = gen.instance_variable_get(:@symbol_ids).fetch('swapcase')
    argument_error = gen.send(:cid, 'ArgumentError')
    raise 'String operation requires ArgumentError' unless argument_error.positive?
    input = W.n(:i32_wrap_i64, children: [W.get('input')])
    value = W.n(:i32_wrap_i64, children: [W.get('value')])
    size = W.n(:i64_shl, children: [W.n(:i64_extend_i32_u, children: [W.n(:memory_size)]), W.c64(16)])
    finish = W.n(:i64_add, children: %w[p n].map { |name| W.n(:i64_extend_i32_u, children: [W.get(name)]) })
    op = ->(name, *args) { W.n("i32_#{name}", children: args) }
    invalid_encoding = op.call(:and, op.call(:ne, W.get('encoding'), W.c(0)), op.call(:ne, W.get('encoding'), W.c(4)))
    fail_if = ->(condition) { W.branch(condition, [W.ret(W.c(1), W.c(0), W.c(0))]) }
    flags = ->(pointer) { W.load(pointer, 4) }
    body = [
      fail_if.call(W.n(:i64_gt_u, children: [finish, size])),
      fail_if.call(op.call(:gt_u, W.get('n'), W.c(1048576))),
      fail_if.call(invalid_encoding),
      W.set('input', W.call('string_copy', W.get('p'), W.get('n'))),
      W.n(:i32_store, 4, 4, children: [input, op.call(:or, op.call(:and, flags.call(input), W.c(-13)), W.get('encoding'))]),
      W.call('vm_send', W.get('input'), W.c(selector), W.c(0), W.c(0), W.c(0), W.c64(0)),
      W.n(:drop), W.n(:local_set, 'value'), W.n(:local_set, 'status'),
      W.branch(W.get('status'), [
        fail_if.call(op.call(:ne, W.get('status'), W.c(1))),
        fail_if.call(op.call(:ne, W.get('encoding'), W.c(0))),
        fail_if.call(op.call(:ne, W.call('vm_kind', W.get('value')), W.c(7))),
        fail_if.call(op.call(:ne, W.call('vm_class', W.get('value')), W.c(argument_error))),
        W.ret(W.c(2), W.c(0), W.c(0))
      ]),
      fail_if.call(op.call(:ne, W.call('vm_kind', W.get('value')), W.c(1))),
      fail_if.call(op.call(:ne, op.call(:and, flags.call(value), W.c(12)), W.get('encoding'))),
      W.c(0), W.call('vm_string_data', W.get('value')), W.load(value, 32)
    ]
    helper = W.function('returning_string_swapcase', [%w[p i32], %w[n i32], %w[encoding i32]],
      %w[i32 i32 i32], [%w[input i64], %w[value i64], %w[status i32]], body, ['returning_string_swapcase'])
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
