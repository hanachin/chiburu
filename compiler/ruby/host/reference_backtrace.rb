# frozen_string_literal: true
module ChiburuWIT
  module ReferenceBacktrace
    W = WireIR
    IR = ChiburuPrototype::ModuleIR

    def reference_backtrace? = @reference_backtrace_index != nil

    def prepare_reference_backtrace
      return unless @symbol_ids.key?('backtrace')
      records = @snapshot.fetch('ireps')
      max = records.map { |row| row.fetch('id') }.max || 0
      raise 'reference backtrace record ID limit' if max > 65_535
      labels = Hash.new('<block>')
      @snapshot.fetch('methods').each { |name, rid| labels[rid] = name.split('#', 2).last }
      pool = {}
      intern = ->(text) { pool[text] ||= [blob(text.b), text.bytesize] }
      index = Array.new((max + 1) * 4, 0)
      records.each do |row|
        points = Array(row['debug_source_maps']).flat_map do |map|
          Array(map['points']).map { |pc, line| [pc, map.fetch('file'), line] }
        end.sort_by(&:first)
        location = row['source_location']
        label = intern.call("#{labels[row.fetch('id')]}'")
        pairs = []
        next_point = 0
        last = nil
        row.fetch('instructions').each_with_index do |instruction, at|
          while next_point < points.length && points[next_point][0] <= instruction.fetch('pc')
            location = points[next_point][1, 2]
            next_point += 1
          end
          next if pairs.any? && location == last
          last = location
          file, line = location
          pointer, length = file && line ? intern.call(file) : [0, 0]
          pairs.concat([at, pointer, length, line || 0])
        end
        next if pairs.empty?
        index[row.fetch('id') * 4, 4] = [blob(pairs.pack('V*')), pairs.length / 4, *label]
      end
      @reference_backtrace_index = [blob(index.pack('V*')), max]
      @reference_backtrace_delimiters = [":", ":in '", "(compiled):in '", "'"].map { |word| intern.call(word) }
      @reference_backtrace_wrappers = %w[Host::Rack::Application#call Host::Rack::Boundary#call].map do |entry|
        @snapshot.fetch('methods')[entry]
      end
    end

    def reference_trace_method_names(fields)
      return fields unless reference_backtrace?
      fields.map do |field|
        next field unless field.style == :native && field.value['id'] == 'vm_object_exec_method'
        body = field.value.fetch('body').dup
        # A method descriptor can supply different names for the same IREP.
        # Pass the dispatch name only to the frame entered by this vm_exec.
        entry = body.index { |node| node['op'] == 'call' && node['arguments'] == ['vm_exec'] }
        raise 'reference trace method entry missing' unless entry
        body.insert(entry, set_trace_global('wit_trace_next_method', W.get('name')))
        IR::AssemblyField.new(:native, field.value.merge('body' => body))
      end
    end

    def native_generic_vm_send
      section = super
      return section unless reference_backtrace?
      IR::AssemblyCatalog.section(section.checked_fields + reference_backtrace_fields)
    end

    def builtins_ir
      code = super
      return code unless reference_backtrace?
      named = trace_i32(:eq, W.get('name'), W.c(@symbol_ids.fetch('backtrace')))
      exception = trace_i32(:eq, W.get('kind'), W.c(7))
      [
        W.branch(trace_i32(:and, named, exception), [
          W.branch(W.get('argc'), [W.ret(W.c(1), W.call('vm_error', W.c(argument_error_class)), W.c64(0))]),
          W.ret(W.c(0), W.call('wit_trace_find', W.get('self')), W.c64(0))
        ])
      ] + code
    end

    private

    def trace_i32(op, *children) = W.n("i32_#{op}", children: children)
    def trace_global(name) = W.n(:global_get, name)
    def set_trace_global(name, value) = W.n(:global_set, name, children: [value])
    def trace_store(pointer, value, offset = 0) = W.n(:i32_store, offset, 4, children: [pointer, value])
    def trace_store64(pointer, value, offset = 0) = W.n(:i64_store, offset, 8, children: [pointer, value])
    def trace_load64(pointer, offset = 0) = W.n(:i64_load, offset, 8, children: [pointer])
    def trace_slot(depth) = trace_i32(:add, trace_global('wit_trace_stack'), trace_i32(:shl, depth, W.c(4)))

    def trace_skip_wrappers
      # Skip only the outer Rack transport frames. Keep the innermost frame
      # when the adapter itself raises before entering the application.
      @reference_backtrace_wrappers.each_with_index.take_while { |id, _| id && id >= 0 }.map do |id, index|
        depth = index + 1
        outer = trace_i32(:eq, W.get('bottom'), W.c(index))
        match = trace_i32(:eq, W.load(trace_slot(W.c(depth))), W.c(id))
        inner = trace_i32(:gt_u, W.get('depth'), W.c(depth))
        W.branch(trace_i32(:and, outer, trace_i32(:and, match, inner)), [W.set('bottom', W.c(depth))])
      end
    end

    def reference_backtrace_fields
      p = W.get('p')
      depth = W.get('depth')
      value = W.get('value')
      head = trace_global('wit_trace_results')
      stack = trace_global('wit_trace_stack')
      next_method = trace_global('wit_trace_next_method')
      enter = [
        W.branch(trace_i32(:eqz, stack), [set_trace_global('wit_trace_stack', W.call('alloc', W.c(129 * 16)))]),
        W.set('slot', trace_slot(trace_global('vm_depth'))),
        trace_store(W.get('slot'), W.get('id')),
        trace_store(W.get('slot'), next_method, 8),
        set_trace_global('wit_trace_next_method', W.c(0))
      ]
      locate = [
        W.set('p', head),
        W.n(:loop, 'find', bodies: [[
          W.branch(trace_i32(:eqz, p), [W.ret(W.c64(0))]),
          W.branch(W.n(:i64_eq, children: [trace_load64(p, 8), value]), [W.ret(trace_load64(p, 16))]),
          W.set('p', W.load(p)), W.n(:br, 'find')
        ]]),
        W.c64(0)
      ]
      collect = [
        W.branch(trace_i32(:ne, W.call('vm_kind', value), W.c(7)), [W.ret]),
        W.branch(W.n(:i64_ne, children: [W.call('wit_trace_find', value), W.c64(0)]), [W.ret]),
        W.set('trace', W.call('new_array', W.c(0))),
        W.set('depth', trace_global('vm_depth')),
        *trace_skip_wrappers,
        W.n(:block, 'done', bodies: [[W.n(:loop, 'frames', bodies: [[
          W.n(:br_if, 'done', children: [trace_i32(:eq, depth, W.get('bottom'))]),
          W.set('p', trace_slot(depth)),
          W.set('text', W.call('wit_trace_label', W.load(p), W.load(p, 4), W.load(p, 8))),
          W.branch(W.n(:i64_ne, children: [W.get('text'), W.c64(0)]),
            [W.n(:drop, children: [W.call('app_array_push', W.get('trace'), W.get('text'))])]),
          W.set('depth', trace_i32(:sub, depth, W.c(1))), W.n(:br, 'frames')
        ]])]]),
        W.set('p', W.call('alloc', W.c(24))),
        trace_store(p, head), trace_store64(p, value, 8), trace_store64(p, W.get('trace'), 16),
        set_trace_global('wit_trace_results', p)
      ]
      globals = %w[wit_trace_stack wit_trace_results wit_trace_next_method].map do |id|
        IR::AssemblyField.new(:global, IR::Global.new(id: id, type: :i32, mutable: true, value: 0))
      end
      globals + [
        W.function('wit_trace_enter', [['id','i32']], [], [['slot','i32']], enter),
        W.function('wit_trace_position', [['at','i32']], [], [],
          [trace_store(trace_slot(trace_global('vm_depth')), W.get('at'), 4)]),
        trace_label_field,
        W.function('wit_trace_find', [['value','i64']], ['i64'], [['p','i32']], locate),
        W.function('wit_trace_capture', [['value','i64']], [],
          [['depth','i32'], ['bottom','i32'], ['p','i32'], ['trace','i64'], ['text','i64']], collect)
      ]
    end

    def trace_label_field
      index, max = @reference_backtrace_index
      colon, separator, compiled, quote = @reference_backtrace_delimiters.map do |pointer, length|
        W.call('string_copy', W.c(pointer), W.c(length))
      end
      p = W.get('p')
      count = W.get('count')
      slot = W.get('slot')
      at = W.get('at')
      concat = ->(left, right) { W.call('string_concat', left, right) }
      file = W.call('string_copy', W.load(p, 4), W.load(p, 8))
      tag = W.n(:i64_or, children: [W.n(:i64_shl, children: [
        W.n(:i64_extend_i32_u, children: [W.load(p, 12)]), W.c64(3)]), W.c64(1)])
      location = concat.call(concat.call(concat.call(file, colon), W.call('vm_scalar_text', tag)), separator)
      method_symbol = W.n(:i64_or, children: [W.n(:i64_shl, children: [
        W.n(:i64_extend_i32_u, children: [W.get('method')]), W.c64(3)]), W.c64(3)])
      body = [
        W.branch(trace_i32(:gt_u, W.get('id'), W.c(max)), [W.ret(W.c64(0))]),
        W.set('slot', trace_i32(:add, W.c(index), trace_i32(:shl, W.get('id'), W.c(4)))),
        W.set('count', W.load(slot, 4)), W.set('p', W.load(slot)),
        W.branch(trace_i32(:eqz, count), [W.ret(W.c64(0))]),
        W.n(:block, 'found', bodies: [[W.n(:loop, 'locations', bodies: [[
          W.n(:br_if, 'found', children: [trace_i32(:eq, count, W.c(1))]),
          W.n(:br_if, 'found', children: [trace_i32(:gt_u, W.load(p, 16), at)]),
          W.set('p', trace_i32(:add, p, W.c(16))), W.set('count', trace_i32(:sub, count, W.c(1))),
          W.n(:br, 'locations')
        ]])]]),
        W.n(:if, children: [W.get('method')], bodies: [
          [W.set('label', concat.call(W.call('vm_symbol_text', method_symbol), quote))],
          [W.set('label', W.call('string_copy', W.load(slot, 8), W.load(slot, 12)))]
        ]),
        # A valid compilation can have no source line for a synthetic frame.
        W.branch(trace_i32(:eqz, W.load(p, 8)), [W.ret(concat.call(compiled, W.get('label')))]),
        concat.call(location, W.get('label'))
      ]
      W.function('wit_trace_label', [['id','i32'], ['at','i32'], ['method','i32']], ['i64'],
        [['slot','i32'], ['p','i32'], ['count','i32'], ['label','i64']], body)
    end
  end
end
