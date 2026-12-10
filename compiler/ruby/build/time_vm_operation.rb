# frozen_string_literal: true
require_relative '../host/compiler_entry'

module ChiburuTimeVMOperation
  IR = ChiburuPrototype::ModuleIR
  W = ChiburuWIT::WireIR
  FORMAT = '%Y-%m-%d %H:%M:%S'

  def assemble(gen)
    assembly = super
    snapshot = gen.instance_variable_get(:@snapshot)
    tables = snapshot.values_at('methods', 'core_methods').compact
    klass = gen.send(:cid, 'Time')
    unless klass.positive? && %w[SingletonClass:Time#__make Time#strftime].all? { |key| tables.any? { |table| table.key?(key) } }
      raise 'Time operation requires the saved Ruby constructor and formatter'
    end
    symbols = gen.instance_variable_get(:@symbol_ids)
    construct, strftime = %w[__make strftime].map { |name| symbols.fetch(name) }
    flag = ->(name, *args) { W.n("i32_#{name}", children: args) }
    fail_if = ->(condition) { W.branch(condition, [W.ret(W.c(1), W.c(0), W.c(0))]) }
    tag = ->(value) { W.n(:i64_or, children: [W.n(:i64_shl, children: [value, W.c64(3)]), W.c64(1)]) }
    put = ->(offset, value) { W.n(:i64_store, offset, 8, children: [W.get('argv'), value]) }
    dispatch = lambda do |receiver, selector, arity|
      [
        W.call('vm_send', receiver, W.c(selector), W.get('argv'), W.c(arity), W.c(0), W.c64(0)),
        W.n(:drop), W.n(:local_set, 'value'), W.n(:local_set, 'status'),
        fail_if.call(W.get('status'))
      ]
    end
    separator = W.get('separator')
    offset = W.get('offset')
    seconds = W.get('seconds')
    signed_offset = W.n(:i64_extend_i32_s, children: [offset])
    local_seconds = W.n(:i64_add, children: [seconds, signed_offset])
    outside_fixnum = lambda do |value|
      flag.call(:or,
        W.n(:i64_lt_s, children: [value, W.c64(-(1 << 60))]),
        W.n(:i64_ge_s, children: [value, W.c64(1 << 60)]))
    end
    format = W.get('format')
    # Materialize the fixed format after the interpreter has initialized
    # its image. The only variable is the ASCII separator at byte 8.
    format_words = FORMAT.ljust(24, "\0").unpack('Q<*')
    format_stores = format_words.each_with_index.map do |word, i|
      W.n(:i64_store, i * 8, 8, children: [format, W.c64(word)])
    end
    value = W.n(:i32_wrap_i64, children: [W.get('value')])
    body = [
      fail_if.call(flag.call(:and, flag.call(:ne, separator, W.c(32)), flag.call(:ne, separator, W.c(84)))),
      fail_if.call(flag.call(:or, flag.call(:lt_s, offset, W.c(-86_399)), flag.call(:gt_s, offset, W.c(86_399)))),
      fail_if.call(outside_fixnum.call(seconds)),
      fail_if.call(outside_fixnum.call(local_seconds)),
      W.set('argv', W.call('alloc', W.c(32))),
      put.call(0, tag.call(seconds)),
      put.call(8, W.c64(1)), # Integer zero for nanoseconds.
      put.call(16, tag.call(signed_offset)),
      put.call(24, W.c64(2)), # false for the UTC flag.
      *dispatch.call(W.call('vm_class_value', W.c(klass)), construct, 4),
      W.set('format', W.call('alloc', W.c(24))),
      *format_stores,
      W.n(:i32_store8, 8, 1, children: [format, separator]),
      put.call(0, W.call('string_copy', format, W.c(FORMAT.bytesize))),
      *dispatch.call(W.get('value'), strftime, 1),
      fail_if.call(flag.call(:ne, W.call('vm_kind', W.get('value')), W.c(1))),
      W.c(0), W.call('vm_string_data', W.get('value')), W.load(value, 32)
    ]
    helper = W.function('vm_time_strftime', [%w[seconds i64], %w[offset i32], %w[separator i32]],
      %w[i32 i32 i32], [%w[argv i32], %w[format i32], %w[value i64], %w[status i32]], body, ['vm_time_strftime'])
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
