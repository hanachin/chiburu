# frozen_string_literal: true
require_relative 'native_clone_receiver_flow'
require_relative 'opcode_register_effects'
require_relative 'core_operations'

module ChiburuPrototype
  # Candidate types at explicit sends only. This pass never changes the
  # callable instruction/child closure. Handler targets start with TOP locals,
  # including ensure/unwind entries whose incoming values are not modeled.
  class RescueReceiverFlow
    Value = Struct.new(:kind, :token, :bound, :classrefs, keyword_init: true)
    TOP = Value.new(kind: :top).freeze
    Result = Struct.new(:send_sites, :world_epoch, :complete, :fallback_reason, :classref_sites, :stability_breakers, keyword_init: true) do
      def complete? = complete == true
    end

    def initialize(snapshot)
      @snapshot = snapshot
      @cfg = CallableBodyClosure.new(snapshot)
      @operands = ConstructorReceiverFlow.new(snapshot)
      generator = File.read(File.join(__dir__, 'generic_generator.rb'))
      @field_source_supported = generator.include?(%q{when 'GETIV' then put(a,"(i64.load offset=32 (i32.add (i32.wrap_i64 (local.get $self)) (i32.mul #{b} (i32.const 8))))")})
      @core_source_supported = generator.include?(%q{op=op.start_with?('SSEND') ? 'CORESELF' : 'CORECALL'}) &&
        generator.include?(%q{(call $core_internal_send #{b} #{receiver} #{args} #{c} (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}})
      runtime = File.read(File.join(__dir__, 'vm_object_parity.wat'))
      @source_supported = generator.include?(%q{when 'RESCUE' then put(b,"(select (i64.const 6) (i64.const 2) (call $vm_is_a #{reg(a)} #{reg(b)}))")}) &&
        runtime.include?("(func $vm_is_a (param $value i64) (param $class i64) (result i32)\n (if (i32.ne (call $vm_kind (local.get $class)) (i32.const 11)) (then (return (i32.const 0))))\n (call $vm_object_class_below (call $vm_object_dispatch_class (local.get $value)) (i32.load offset=32 (i32.wrap_i64 (local.get $class)))))")
    end

    def analyze(record, runtime_bound:, world_epoch:, classref_receivers: false)
      @classref_receivers = classref_receivers == true && @field_source_supported
      return denied(world_epoch, 'exception receiver source/world gate denied') unless runtime_bound && @source_supported
      return denied(world_epoch, 'exception record structural validation failed') unless
        @cfg.send(:validate_record, record).nil?
      instructions = record.fetch('instructions')
      nregs = record['nregs']
      return denied(world_epoch, 'exception register table malformed') unless
        nregs.is_a?(Integer) && nregs.positive? && nregs <= 65_535
      return denied(world_epoch, 'exception register operands malformed') unless instructions.all? do |i|
        !i.key?('core_fixed') && supported_core_annotation?(record, i) &&
          @operands.send(:valid_register_operands?, record, i['op'], i['args'], nregs) &&
          (!%w[JMPIF JMPNOT JMPNIL].include?(i['op']) || i['args'][0].between?(0, nregs - 1))
      end
      by_pc = instructions.each_with_index.to_h { |i, index| [i.fetch('pc'), index] }
      by_pc[record.fetch('ilen')] = instructions.length
      # All handler entries are considered even when their protected block is
      # unreachable. This intentionally loses precision instead of guessing an
      # exceptional, ensure, break, or nonlocal return projection.
      entries = ([0] + record.fetch('catch_handlers').map { |h| by_pc.fetch(h.fetch('target')) }).uniq
      states = entries.to_h { |index| [index, Array.new(nregs, TOP)] }
      queue = entries.dup
      queued = entries.to_set
      iterations = 0
      until queue.empty?
        index = queue.shift
        queued.delete(index)
        next unless index < instructions.length
        iterations += 1
        return denied(world_epoch, 'exception receiver flow budget exceeded') if iterations > 100_000
        input = states.fetch(index)
        i = instructions.fetch(index)
        output = transfer(record, i, input)
        edges = @cfg.send(:successors, record, index, by_pc)
        return denied(world_epoch, 'exception normal successor malformed') if edges[:error]
        edges.fetch(:indices).each do |dest|
          next unless dest < instructions.length
          edge = output
          predicate = input[i['args'][0]] if %w[JMPIF JMPNOT].include?(i['op'])
          if predicate&.kind == :predicate
            target_pc = @cfg.send(:branch_target_pc, record, index, i['args'][1])
            target = by_pc.fetch(target_pc)
            # A branch whose target equals fallthrough does not imply either
            # truth value. Both paths must be joined without refinement.
            if target != index + 1 && ((i['op'] == 'JMPIF' && dest == target) ||
                (i['op'] == 'JMPNOT' && dest != target))
              edge = output.map do |value|
                %i[exception instance].include?(value.kind) && value.token == predicate.token ?
                  Value.new(kind: :instance, token: value.token, bound: predicate.bound).freeze : value
              end
            end
          end
          joined = states.key?(dest) ? join(states.fetch(dest), edge) : edge
          next if states[dest] == joined
          states[dest] = joined
          queue << dest if queued.add?(dest)
        end
      end
      # Read final fixed-point states; never retain facts seen only during an
      # early worklist iteration before a later incoming TOP path arrives.
      sites = instructions.each_with_index.filter_map do |i, index|
        next unless %w[SEND SEND0].include?(i['op']) && !i.key?('core_operation')
        value = states[index]&.fetch(i['args'][0], TOP) || TOP
        fact = value.kind == :instance ? NativeCloneReceiverFlow::Fact.owner(value.bound) :
          NativeCloneReceiverFlow::Fact.top('no successful rescue type reaches this receiver')
        static = i['op'] == 'SEND0' || (i['args'][2] & 0xff) < 15
        {'site'=>{'irep'=>record['id'], 'pc'=>i['pc'], 'op'=>i['op']},
          'receiver_fact'=>fact, 'static_receiver_send'=>static,
          'argument_shape'=>static ? 'fixed_positional_no_block_or_keywords' : 'top',
          'fact_origin'=>'successful RESCUE branch; handler-entry locals are TOP'}
      end
      classref_sites = @classref_receivers ? instructions.each_with_index.filter_map do |i, index|
        next unless %w[SEND SEND0].include?(i['op']) && !i.key?('core_operation')
        value = states[index]&.fetch(i['args'][0], TOP)
        next unless value&.kind == :classref && value.classrefs
        {'site'=>{'irep'=>record['id'], 'pc'=>i['pc'], 'op'=>i['op']},
         'selector'=>record.fetch('symbols')[i['args'][1]],
         'receiver_fact'=>ConstructorReceiverFlow::Fact.exact_classrefs(value.classrefs),
         'scope'=>'normal read of saved constant; handler entry registers are TOP'}
      end : []
      breakers = instructions.select do |i|
        ConstructorReceiverFlow::WORLD_MUTATION_OPS.include?(i['op']) ||
          (ConstructorReceiverFlow::SENDS.include?(i['op']) &&
            ConstructorReceiverFlow::WORLD_MUTATION_SELECTORS.include?(record.fetch('symbols')[i['args'][1]]))
      end
      Result.new(send_sites: sites.freeze, classref_sites: classref_sites.freeze,
        stability_breakers: breakers.freeze, world_epoch: world_epoch, complete: true).freeze
    rescue StandardError, SystemStackError => error
      denied(world_epoch, "exception receiver flow failed closed: #{error.class}")
    end

    private

    def denied(epoch, reason)
      Result.new(send_sites: [], world_epoch: epoch, complete: false, fallback_reason: reason).freeze
    end

    # Annotated core calls retain normal fallthrough plus the independently
    # seeded handler entries. No register fact survives such a call, including
    # a nominally pure primitive. This grants neither purity nor a return type.
    def supported_core_annotation?(record, instruction)
      return true unless instruction.key?('core_operation')
      return false unless @core_source_supported && %w[SEND SEND0 SSEND SSEND0].include?(instruction['op'])
      entry = CoreOperations::CATALOG[instruction['core_operation']]
      return false unless entry
      args = instruction['args']
      argc = instruction['op'].end_with?('0') ? 0 : args[2]
      record.fetch('symbols')[args[1]] == entry[1] && argc == entry[2]
    end

    def join(left, right)
      left.zip(right).map { |a, b| a == b ? a : TOP }
    end

    def transfer(record, i, input)
      op = i['op']; a, b = i['args']
      output = input.dup
      return output.fill(TOP) if i.key?('core_operation')
      case op
      when 'MOVE'
        output[a] = input[b]
      when 'EXCEPT'
        # Re-entering the same EXCEPT in a loop creates a different exception;
        # old aliases must not share the new occurrence's static token.
        token = i['pc']
        output.map! { |v| v.token == token ? TOP : v }
        output[a] = Value.new(kind: :exception, token: token).freeze
      when 'GETCONST'
        fact = @operands.send(:constant_lookup, record.fetch('symbols')[b])
        output.fill(TOP) if @classref_receivers && !fact.exact_classrefs?
        output[a] = constant_value(fact)
      when 'GETIV'
        if @classref_receivers
          output[a] = TOP # Source-bound raw field read has no Ruby callback.
        else
          output.fill(TOP)
        end
      when 'GETMCNST'
        value = input[a]
        fact = if @classref_receivers && value.kind == :classref && value.classrefs
          @operands.send(:qualified_constant_lookup,
            ConstructorReceiverFlow::Fact.exact_classrefs(value.classrefs), record.fetch('symbols')[b])
        end
        if fact&.exact_classrefs?
          output[a] = constant_value(fact)
        else
          output.fill(TOP)
        end
      when 'RESCUE'
        exception = input[a]; klass = input[b]
        output[b] = if %i[exception instance].include?(exception.kind) && klass.kind == :classref && klass.bound
          bound = ReceiverDispatchContext::Bound.new(kind: 'owner_ancestor', anchor: klass.bound).freeze
          Value.new(kind: :predicate, token: exception.token, bound: bound).freeze
        else
          TOP
        end
      else
        # Unknown helpers and callback-capable opcodes clear every local. In
        # particular a saved child can SETUPVAR during a call. No purity is
        # inferred from a type declaration or a rescued exception.
        effect = OpcodeRegisterEffects.describe(record, i)
        if effect.local_normal?
          effect.writes.each { |register| output[register] = TOP }
        else
          output.fill(TOP)
        end
      end
      output
    end

    def constant_value(fact)
      return TOP unless fact.exact_classrefs? && (@classref_receivers || fact.classrefs.one?)
      Value.new(kind: :classref, bound: fact.classrefs.one? ? fact.classrefs.first : nil,
        classrefs: fact.classrefs).freeze
    end
  end
end
