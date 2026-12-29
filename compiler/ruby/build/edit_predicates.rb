# frozen_string_literal: true
require 'set'
require_relative 'text_parameters'

module ChiburuBuild
  # A predicate is a closed, total function of two exact Integers. The
  # caller owns the reads producing them and consumes only a Boolean.
  # Keep the old caller only if *all* instructions outside that region
  # agree, including edges entering and leaving it.
  class EditPredicates
    class OutsideDomain < StandardError; end
    COMPARE = {'==' => 0x51, '<' => 0x53, '>' => 0x55, '<=' => 0x57, '>=' => 0x59}.freeze
    MATH = {'+' => 0x7c, '-' => 0x7d, '*' => 0x7e}.freeze
    SYMBOL = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB LOADSYM GETGV SETGV GETSV SETSV GETIV SETIV
                GETCV SETCV GETCONST SETCONST GETMCNST SETMCNST KEY_P KARG].freeze
    JUMPS = %w[JMP JMPIF JMPNOT JMPNIL JMPUW].freeze
    LEFT = [:input, 0].freeze
    RIGHT = [:input, 1].freeze
    Site = Data.define(:key, :start, :size, :reg, :right, :left, :expression)

    def initialize
      @sites = {}
      @keys = {}
      @latest = {}
    end

    def record(row)
      return row unless row.fetch('catch_handlers', []).empty?
      id = row.fetch('id')
      ins = row.fetch('instructions')
      code = nil
      targets = ins.each_with_index.filter_map do |jump, j|
        target(jump, ins[j + 1]['pc']) if JUMPS.include?(jump['op']) && ins[j + 1]
      end.to_set
      ins.each_with_index do |call, i|
        next unless i >= 2 && call['op'] == 'SEND' && call['args'][2] == 1
        dest, selector = call['args']
        op = row['symbols'][selector]
        next unless COMPARE.key?(op) && dest >= row.fetch('nlocals')
        rhs = ins[i-1]
        next unless rhs['args'].first == dest + 1
        local = rhs['op'] == 'MOVE' && rhs['args'][1] < row['nlocals']
        next unless local || literal(rhs)
        next if op == '==' && local
        # Isolate pre-existing arithmetic as well. Keep both operand
        # producers in the caller so loads and sends run exactly once.
        first = i - 1
        steps = []
        while first >= 3
          arg, send = ins[first - 2, 2]
          break unless arg['args'].first == dest + 1 && (n = literal(arg))
          break unless send['op'] == 'SEND' && send['args'][0] == dest && send['args'][2] == 1
          step = row['symbols'][send['args'][1]]
          break unless MATH.key?(step)
          steps << [step, n]
          first -= 2
        end
        next if i + 1 - first > 64
        lhs = ins[first - 1]
        next unless %w[MOVE SEND0].include?(lhs['op']) && lhs['args'].first == dest
        use = ins[i+1]
        next unless use && %w[JMPIF JMPNOT RETURN].include?(use['op']) && use['args'].first == dest
        # A second edge to the RHS may carry a different left operand.
        next if ins[first..i].any? { |insn| targets.include?(insn['pc']) }
        left = lhs['args'][1] if lhs['op'] == 'MOVE' && lhs['args'][1] < row['nlocals']
        key = @keys[[id, i]] ||= @keys.size
        value = steps.reverse_each.reduce(LEFT) { |v, (step, n)| [step, v, [:literal, n]] }
        site = Site.new(key, first, i + 1 - first, dest, local ? rhs['args'][1] : nil, left, [op, value, RIGHT])
        group = (@sites[id] ||= {})
        previous = group[i] ||= site
        raise EditCheckpoints::Invalid unless site == previous
        code ||= ins.dup
        # Preserve bytecode PCs and source locations for the caller.
        (first...(i - 1)).each { |j| code[j] = ins[j].merge('op'=>'NOP', 'args'=>[]) }
        code[i] = call.merge('op'=>'EDIT_PREDICATE', 'args'=>[dest, key])
      end
      code ? row.merge('instructions'=>code) : row
    end

    def defaults
      @sites.values.flat_map(&:values).to_h { |site| [site.key, Function.new(site.expression)] }
    end

    def update(id, old, row, functions)
      sites = @sites[id] or return row
      if (cached = @latest[id]) && cached.first == row
        functions.merge!(cached.last)
        return old.merge('pool'=>row['pool'])
      end
      delta = row['instructions'].size - old['instructions'].size
      return unless delta.abs <= 62
      if delta.zero?
        # Independent edits in this method still use the normal literal
        # slots or checkpoint path when all comparison calls are unchanged.
        return row if sites.values.all? { |site| same_region?(site, old, row, site.start) }
      end
      # Align against unchanged instructions and control-flow edges.
      # Several sites may change together. Try each possible location
      # for a length change without exploring combinations of intervals.
      baseline = sites.values.map { |site| [site.start, site.start + site.size] }
      outer = outline(old, baseline) or return
      (delta.zero? ? [nil] : sites.keys).each do |resized|
        ranges = sites.map do |i, site|
          first = site.start + (resized && i > resized ? delta : 0)
          [first, first + site.size + (i == resized ? delta : 0)]
        end
        next unless ranges.all? { |first, stop| (stop - first).between?(2, 64) }
        next unless outer == outline(row, ranges)
        updates = {}
        valid = sites.values.zip(ranges).all? do |site, (first, stop)|
          next true if stop - first == site.size && same_region?(site, old, row, first)
          expression = execute(site, row, first, stop)
          updates[site.key] = Function.new(expression) if expression
        end
        next unless valid
        functions.merge!(updates)
        @latest[id] = [row, updates]
        return old.merge('pool'=>row['pool'])
      end
      nil
    end

    private

    def same_region?(site, old, row, first)
      site.size.times.all? do |n|
        a = old['instructions'][site.start + n]
        b = row['instructions'][first + n]
        next false unless a['op'] == b['op']
        if a['op'] == 'SEND'
          a['args'][0] == b['args'][0] && a['args'][2] == b['args'][2] &&
            old['symbols'][a['args'][1]] == row['symbols'][b['args'][1]]
        else
          a['args'] == b['args']
        end
      end
    end

    def literal(ins)
      op = ins.fetch('op')
      return -1 if op == 'LOADI__1'
      return op[-1].to_i if /\ALOADI_[0-7]\z/.match?(op)
      TextParameters.immediate(ins)
    end

    def target(ins, after)
      offset = ins['args'].last
      after + (offset >= 32768 ? offset - 65536 : offset)
    end

    # Label relocation is permitted. A jump into the middle of a slice,
    # new rescue handler, different register source or moved caller line
    # invalidates the cached continuation.
    def outline(row, ranges)
      code = row['instructions']
      return unless code[ranges.last.last] && row.fetch('catch_handlers', []).empty?
      hidden = Set.new
      ranges.each { |first, stop| hidden.merge(first...stop) }
      labels = {}
      code.each_with_index do |ins, i|
        next if hidden.include?(i)
        labels[ins['pc']] = labels.size
      end
      maps = row.fetch('debug_source_maps', [])
      return if maps.size > 1
      points = maps.first&.fetch('points', []) || []
      cursor = 0
      line = nil
      shape = []
      code.each_with_index do |ins, i|
        while cursor < points.size && points[cursor].first <= ins['pc']
          line = points[cursor].last
          cursor += 1
        end
        next if hidden.include?(i)
        op, args = ins.fetch('op'), ins.fetch('args').dup
        if SYMBOL.include?(op)
          args[1] = row['symbols'].fetch(args[1])
        elsif JUMPS.include?(op)
          return unless code[i+1]
          args[-1] = labels.fetch(target(ins, code[i+1]['pc'])) { return }
        elsif %w[CLASS MODULE ALIAS UNDEF DEF TDEF SDEF].include?(op)
          return
        end
        shape << [op, args, line]
      end
      [row.except('ilen','position','instructions','symbols','nregs','debug_source_maps','pool'), shape]
    end

    # Execute only the changed register program over the saved inputs.
    # No path may read another local, invoke guest code or write outside
    # the expression stack. A comparison is the only live result.
    def execute(site, row, first, stop)
      reg = site.reg
      code = row.fetch('instructions')
      slots = {reg => LEFT}
      branches = []
      (first...stop).each do |index|
        ins = code[index]
        dst, src, argc = ins.fetch('args')
        return unless dst && dst >= reg
        # Don't discard an unevaluated arithmetic node. Even if its
        # value is unused, the operation could raise.
        if (n = literal(ins))
          return if slots.key?(dst)
          slots[dst] = [:literal, n]
        elsif ins['op'] == 'MOVE'
          return if slots.key?(dst)
          # No arbitrary temporary copies. Every arithmetic node has a
          # single consumer, bounding both expansion and evaluation cost.
          slots[dst] = if src == site.right
            RIGHT
          elsif src == site.left
            LEFT
          else
            return
          end
        elsif ins['op'] == 'SEND' && argc == 1
          op = row['symbols'].fetch(src)
          return unless MATH.key?(op) || COMPARE.key?(op)
          a, b = slots[dst], slots.delete(dst + 1)
          return unless a && b && !COMPARE.key?(a.first) && !COMPARE.key?(b.first)
          slots[dst] = [op, a, b]
        elsif %w[JMPIF JMPNOT].include?(ins['op'])
          # Short-circuit chains can jump to another test or directly to
          # the common exit. Save the path condition at each join.
          return unless slots.size == 1 && dst == reg && COMPARE.key?(slots[reg]&.first)
          to = target(ins, code[index + 1]['pc'])
          return unless to > ins['pc'] && to <= code[stop]['pc']
          branches << [ins['pc'], to, ins['op'], slots.fetch(reg)]
          slots.clear
        else
          return
        end
      end
      result = slots[reg]
      return unless slots.size == 1 && result && COMPARE.key?(result.first)
      # A jump into another test joins the two left operands before
      # proceeding. Only properly nested short-circuit edges qualify.
      join(branches, code[stop]['pc'], result)
    end

    def join(branches, exit_pc, result)
      until branches.empty?
        pc, to, op, condition = branches.pop
        return unless to == exit_pc
        while !branches.empty? && branches.last[1] == pc
          prior, _, prior_op, left = branches.pop
          condition = [prior_op == 'JMPIF' ? :or : :and, left, condition]
          pc = prior
        end
        result = [op == 'JMPIF' ? :or : :and, condition, result]
      end
      result
    end

    class Function
      attr_reader :expression

      def initialize(expression)
        @expression = expression
      end

      # Each compiled specialization contributes its own proven input
      # bounds. Recheck all intermediate ranges before publishing bytes.
      def emit(bounds)
        @bounds = bounds
        @body = +"\x00".b # no local declarations
        lower(@expression)
        @body << 0x0b
      end

      private

      def lower(node)
        op, a, b = node
        case op
        when :input
          @body << 0x20 << a
          @bounds.fetch(a)
        when :and, :or
          lower(a)
          @body << 0x04 << 0x7f # if (result i32)
          op == :or ? @body << 0x41 << 1 : lower(b)
          @body << 0x05 # else
          op == :or ? lower(b) : @body << 0x41 << 0
          @body << 0x0b
        when :literal
          @body << 0x42
          n = a
          until (-64..63).cover?(n)
            @body << (0x80 | (n & 127))
            n >>= 7
          end
          @body << (n & 127)
          [a, a]
        else
          x, y = lower(a), lower(b)
          if (byte = COMPARE[op])
            @body << byte
            return
          end
          byte = MATH.fetch(op)
          interval = x.product(y).map { |l, r| l.public_send(op, r) }.minmax
          unless interval.first >= -(1 << 60) && interval.last < (1 << 60)
            raise OutsideDomain
          end
          @body << byte
          interval
        end
      end
    end
  end
end
