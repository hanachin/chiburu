# frozen_string_literal: true
require 'set'
require_relative 'demand_receiver_retention_adapter'

module ChiburuPrototype
  # Narrow catalog-independent proof for a public root method whose exact
  # IREP uses literal/fresh aggregate operations and optional forward-only
  # nested ensure cleanup. This does not certify the native callback catalog.
  class PrimitiveCallFreeRetentionProof
    VERSION = 'primitive-call-free-retention-v2-ensure-control'
    MAX_STRING_BYTES = 1_048_520
    MAX_INT61 = (1 << 60)

    def initialize(snapshot, structural_baseline_ids:, class_proof:, structural_manifest: {})
      @snapshot = snapshot
      @baseline = structural_baseline_ids.to_set
      @class_proof = class_proof
      @structural_manifest = structural_manifest
      records = snapshot.is_a?(Hash) ? snapshot['ireps'] : nil
      @ireps = records.is_a?(Array) ? records.filter_map do |row|
        [row['id'], row] if row.is_a?(Hash)
      end.to_h : {}
      @initialization_errors = []
      @initialization_errors << 'snapshot IREP table is malformed' unless records.is_a?(Array)
      @errors = []
      @checks = {}
    end

    def analyze
      @errors.concat(@initialization_errors)
      @checks['catalog_ids_are_unique_uint32'] = valid_catalog_ids?
      @errors << 'object/class/IREP IDs must be unique unsigned 32-bit integers' unless @checks['catalog_ids_are_unique_uint32']
      root_id = @snapshot['root_app_id']
      lookup = DemandReceiverRetentionAdapter.audit_entry_lookup(@snapshot, root_id)
      @checks['exact_public_runtime_entry_lookup'] = lookup['valid'] == true
      @errors.concat(Array(lookup['errors']).map { |reason| "entry lookup: #{reason}" }) unless lookup['valid']
      entry = lookup['valid'] ? lookup['resolved_entry'] : nil
      root_record = @ireps[entry]

      adapter = @class_proof.fetch('demand_receiver_query', {})
      adapter = {} unless adapter.is_a?(Hash)
      raw = adapter.fetch('raw_app_call_query', {})
      raw = {} unless raw.is_a?(Hash)
      raw_validation = raw.fetch('validation', {})
      raw_validation = {} unless raw_validation.is_a?(Hash)
      raw_complete = adapter['raw_entry_query_complete'] == true &&
        raw['invoked'] == true && raw['query_finished'] == true && raw['query_fallback'].nil? &&
        adapter['input_authority'] == 'GuestHost.call JSON codec profile only; no Rack RBS hints or required fields' &&
        raw['scope'] == 'DemandReceiverQuery default unconstrained app_call input (no host codec profile or Rack hints)' &&
        raw['candidate_graph_complete'] == true && raw_validation['valid'] == true &&
        raw_validation['candidate_graph_complete'] == true &&
        raw_validation['unknown_ledger_empty'] == true &&
        raw_validation['all_in_process_context_outcomes_closed'] == true &&
        raw_validation['all_reported_sites_have_closed_receiver_and_dispatch'] == true &&
        raw.fetch('query_unknowns', nil) == []
      @checks['same_snapshot_unannotated_raw_entry_query_closed'] = raw_complete &&
        adapter['snapshot_identity_preserved'] == true &&
        adapter['snapshot_phase'] == 'GenericGenerator normalized snapshot after core-library installation' &&
        adapter['entry_irep'] == entry && adapter['root_object_id'] == root_id &&
        adapter.dig('entry_lookup', 'valid') == true &&
        adapter.dig('entry_lookup', 'resolved_entry') == entry &&
        adapter.dig('entry_lookup', 'winner', 'status') == 'saved_mapping' &&
        adapter.dig('entry_lookup', 'visibility') == 'public' &&
        raw['snapshot_sha256_before'] == adapter['snapshot_sha256_before'] &&
        raw['snapshot_sha256_after'] == adapter['snapshot_sha256_before']
      @errors << 'unannotated raw app_call entry query is not closed on the same normalized snapshot' unless @checks['same_snapshot_unannotated_raw_entry_query_closed']

      primitive = root_record && verify_primitive_entry(root_record)
      @checks['entry_irep_is_closed_callback_free_primitive'] = !!primitive
      @errors << (@primitive_error || 'root entry IREP is not in the supported primitive subset') unless primitive
      @checks['forward_only_ensure_control_flow_proven'] = !!(primitive && primitive['ensure_control_proof'])

      roots = preserved_roots(lookup, entry)
      @checks['additional_callable_and_helper_roots_preserved'] = roots['complete']
      @errors.concat(roots['errors'])

      all_mapping_targets = mapping_targets
      @errors.concat(@mapping_errors)
      owner_set = roots['owners']
      retained = roots['ireps'] | all_mapping_targets.filter_map do |owner, id|
        id if owner_set.include?(owner)
      end.to_set
      retained << entry if entry
      retained = close_structural_edges(retained)

      @checks['candidate_is_subset_of_structural_baseline'] = retained.subset?(@baseline)
      @errors << 'primitive retained IREP candidate escapes the independent structural baseline' unless @checks['candidate_is_subset_of_structural_baseline']
      @checks['class_and_heap_metadata_unchanged'] = true
      @checks['global_native_callback_catalog_still_unverified'] =
        @class_proof.dig('native_callback_contract', 'verified') == false &&
        @class_proof.dig('native_callback_source_audit', 'complete') == false
      @errors << 'global native callback gate unexpectedly differs from its blocked state' unless @checks['global_native_callback_catalog_still_unverified']

      removed = @baseline - retained
      kept_owners = owner_set.to_a.sort
      {
        'version' => VERSION,
        'scope' => 'exact public root app_call entry containing only ENTER(1 required), literal/fresh aggregate operations, MOVE, RETURN, and validated forward-only nested type-1 ensure cleanup via EXCEPT/RAISEIF; explicit branches, jumps, rescue handlers, children, and annotations are refused',
        'complete' => @errors.empty?,
        'compiler_selection_authorized' => @errors.empty?,
        'compiler_selection_applied' => false,
        'actual_deletion_applied' => false,
        'entry_irep' => entry,
        'root_object_id' => root_id,
        'root_entry_lookup' => lookup,
        'primitive_instruction_proof' => primitive,
        'checks' => @checks,
        'blockers' => @errors.uniq,
        'global_native_callback_gate_used' => false,
        'global_native_callback_gate_verified' => @class_proof.dig('native_callback_contract', 'verified'),
        'global_native_callback_source_audit_complete' => @class_proof.dig('native_callback_source_audit', 'complete'),
        'raw_entry_query' => raw.slice('invoked', 'scope', 'query_finished', 'query_fallback', 'query_metrics', 'query_unknowns', 'candidate_graph_complete', 'snapshot_sha256_before', 'snapshot_sha256_after'),
        'raw_entry_outcome_validation' => {
          'valid' => raw_validation['valid'],
          'candidate_graph_complete' => raw_validation['candidate_graph_complete'],
          'unknown_ledger_empty' => raw_validation['unknown_ledger_empty'],
          'all_in_process_context_outcomes_closed' => raw_validation['all_in_process_context_outcomes_closed'],
          'all_reported_sites_have_closed_receiver_and_dispatch' => raw_validation['all_reported_sites_have_closed_receiver_and_dispatch'],
          'contexts' => Array(raw.dig('report', 'adapter_context_outcome_audit', 'contexts')).map do |context|
            context.slice('outcome_count', 'outcome_families', 'closed')
          end
        },
        'additional_roots' => roots.slice('preserved_root_ireps', 'preserved_helper_ireps', 'preserved_extra_owner_count', 'preserved_extra_owner_sample', 'closure_count', 'method_value_count', 'fixed_helper_count', 'native_enum_helper_count'),
        'retained_class_owners' => kept_owners,
        'retained_ireps' => retained.to_a.sort,
        'candidate_removed_ireps' => removed.to_a.sort,
        'candidate_removed_irep_count' => removed.length,
        'retention_basis' => 'preserve structural-only baseline IDs, all methods of root lookup/builtin/saved-heap/native/callable/helper owners, saved callable/helper roots, and structural child/fixed edges; only other owners and their otherwise unreferenced method bodies are candidates',
        'metadata_policy' => 'class, heap, symbol, source, IREP-ID, and object identities stay intact; descriptor slot numbering is preserved and inactive descriptor rows are zeroed',
        'method_mapping_policy' => 'runtime app method mappings remain for kept owners only when their target body remains; class/native metadata stays intact',
        'source_callback_independence' => 'the primitive entry contains no SEND/CORECALL/FIXEDCALL/implicit callback-capable opcode; the sealed global native-callback catalog remains unverified'
      }
    rescue StandardError => error
      {'version' => VERSION, 'complete' => false, 'compiler_selection_authorized' => false,
        'compiler_selection_applied' => false, 'actual_deletion_applied' => false,
        'blockers' => ["primitive proof refused: #{error.class}: #{error.message}"],
        'checks' => @checks || {}}
    end

    private

    def verify_primitive_entry(record)
      @primitive_error = nil
      return primitive_fail('entry IREP is not a Hash') unless record.is_a?(Hash)
      instructions = record['instructions']
      return primitive_fail('entry instruction/catch/child metadata is malformed') unless
        instructions.is_a?(Array) && record['nregs'].is_a?(Integer) && record['nregs'].between?(3, 256) &&
        record['nlocals'].is_a?(Integer) && record['nlocals'].between?(2, record['nregs']) &&
        record['ilen'].is_a?(Integer) && record['ilen'].between?(1, 0xffff_ffff) &&
        record.fetch('children', []).is_a?(Array) && record.fetch('children', []).empty? &&
        record.fetch('catch_handlers', []).is_a?(Array) &&
        record.fetch('pool', []).is_a?(Array) && record.fetch('symbols', []).is_a?(Array)
      return primitive_fail('entry IREP has an invalid instruction count or PC sequence') if instructions.length < 2 ||
        instructions.any? { |row| !row.is_a?(Hash) || !row['pc'].is_a?(Integer) || !row['args'].is_a?(Array) } ||
        instructions.any? { |row| row['pc'] < 0 || row['pc'] >= record['ilen'] } ||
        instructions.first['pc'] != 0 ||
        instructions.map { |row| row['pc'] }.uniq.length != instructions.length ||
        instructions.each_cons(2).any? { |left, right| left['pc'] >= right['pc'] }
      return primitive_fail('entry instruction carries unmodeled compiler metadata') unless
        instructions.all? { |row| (row.keys - %w[pc op args]).empty? }
      enter = instructions.first
      finish = instructions.last
      return primitive_fail('entry must begin ENTER with exactly one required argument and no other parameter flags') unless
        enter['op'] == 'ENTER' && enter['args'] == [1 << 18]
      return primitive_fail('entry must end with ordinary RETURN') unless finish['op'] == 'RETURN' && finish['args'].length == 1
      return primitive_fail('only the final instruction may return') if instructions[1...-1].any? { |ins| ins['op'] == 'RETURN' }

      pc_to_index = instructions.each_with_index.to_h { |ins, index| [ins['pc'], index] }
      control = primitive_ensure_control_model(record, instructions, pc_to_index)
      return false unless control

      # In the captured MRBC frame, register 0 is self and register 1 is the
      # required env argument. They remain untrusted until explicitly overwritten.
      states = {instructions.first['pc'] => (0..1).to_h do |reg|
        [reg, {'kind' => 'untrusted_guest_input', 'register' => reg,
          'origin' => reg.zero? ? 'self' : 'required app_call argument'}]
      end}
      trace = []
      return_fact = nil
      final_registers = nil

      instructions.each_with_index do |ins, index|
        pc = ins['pc']
        op = ins['op']
        args = ins['args']
        incoming = states[pc]
        return primitive_fail("instruction at PC #{pc} is unreachable in the validated forward-only graph") unless incoming
        registers = incoming.dup

        case op
        when 'ENTER'
          return primitive_fail('ENTER may appear only at PC 0 with the exact required-argument contract') unless
            index.zero? && pc.zero? && args == [1 << 18]
        when 'LOADNIL', 'LOADTRUE', 'LOADFALSE'
          return primitive_fail("#{op} operand shape is invalid") unless args.length == 1 && reg_in_range?(args[0], record)
          registers[args[0]] = {'kind' => op == 'LOADNIL' ? 'nil' : op == 'LOADTRUE' ? 'true' : 'false'}
        when 'LOADI_0', 'LOADI_1', 'LOADI_2', 'LOADI_3', 'LOADI_4', 'LOADI_5', 'LOADI_6', 'LOADI_7'
          return primitive_fail("#{op} operand shape is invalid") unless args.length == 1 && reg_in_range?(args[0], record)
          registers[args[0]] = {'kind' => 'integer', 'value' => op.delete_prefix('LOADI_').to_i}
        when 'LOADI__1'
          return primitive_fail('LOADI__1 operand shape is invalid') unless args.length == 1 && reg_in_range?(args[0], record)
          registers[args[0]] = {'kind' => 'integer', 'value' => -1}
        when 'LOADI8', 'LOADINEG', 'LOADI16', 'LOADI32'
          return primitive_fail("#{op} operand shape/range is invalid") unless integer_load_args_valid?(op, args, record)
          value = case op
          when 'LOADI8' then args[1]
          when 'LOADINEG' then -args[1]
          when 'LOADI16' then (args[1] & 0xffff) >= 0x8000 ? (args[1] & 0xffff) - 0x10000 : (args[1] & 0xffff)
          when 'LOADI32'
            word = ((args[1] & 0xffff) << 16) | (args[2] & 0xffff)
            word >= 0x80000000 ? word - 0x1_0000_0000 : word
          end
          return primitive_fail("#{op} immediate is outside exact Int61 range") unless value.is_a?(Integer) && value >= -MAX_INT61 && value < MAX_INT61
          registers[args[0]] = {'kind' => 'integer', 'value' => value}
        when 'STRING'
          return primitive_fail('STRING operand/pool index is invalid') unless args.length == 2 && reg_in_range?(args[0], record) &&
            args[1].is_a?(Integer) && args[1] >= 0 && args[1] < record['pool'].length
          pool = record['pool'][args[1]]
          return primitive_fail('STRING pool entry is not an exact bounded UTF-8 literal') unless
            pool.is_a?(Hash) && pool['type'] == 0 && pool['bytes'].is_a?(String) &&
            pool['bytes'].match?(/\A(?:[0-9a-fA-F]{2})*\z/) && pool['bytes'].length / 2 <= MAX_STRING_BYTES &&
            [pool['bytes']].pack('H*').force_encoding(Encoding::UTF_8).valid_encoding?
          registers[args[0]] = {'kind' => 'string', 'pool_index' => args[1]}
        when 'HASH'
          return primitive_fail('only zero-pair HASH construction is in the subset') unless
            args.length == 2 && reg_in_range?(args[0], record) && args[1] == 0
          registers[args[0]] = {'kind' => 'fresh_hash', 'length' => 0}
        when 'ARRAY'
          return primitive_fail('ARRAY source range is malformed or contains an unproven/control register') unless
            args.length == 2 && reg_in_range?(args[0], record) && args[1].is_a?(Integer) && args[1] >= 0 &&
            args[0] + args[1] <= record['nregs'] && range_proven?(registers, args[0], args[1])
          registers[args[0]] = {'kind' => 'fresh_array', 'length' => args[1]}
        when 'ARRAY2'
          return primitive_fail('ARRAY2 source range is malformed or contains an unproven/control register') unless
            args.length == 3 && reg_in_range?(args[0], record) && reg_in_range?(args[1], record) &&
            args[2].is_a?(Integer) && args[2] >= 0 && args[1] + args[2] <= record['nregs'] &&
            range_proven?(registers, args[1], args[2])
          registers[args[0]] = {'kind' => 'fresh_array', 'length' => args[2]}
        when 'MOVE'
          return primitive_fail('MOVE reads env/self, a pending control slot, or an undefined/untrusted register') unless
            args.length == 2 && reg_in_range?(args[0], record) && reg_in_range?(args[1], record) &&
            args[1] != 1 && primitive_data_fact?(registers[args[1]])
          registers[args[0]] = registers.fetch(args[1]).dup
        when 'EXCEPT'
          return primitive_fail('EXCEPT operand does not match a validated type-1 catch target') unless
            args.length == 1 && reg_in_range?(args[0], record) && control['slots_by_target'].key?(pc) &&
            control['register_by_target'][pc] == args[0]
          registers[args[0]] = {'kind' => 'pending_control', 'slot' => control['slots_by_target'].fetch(pc),
            'handler_target' => pc}
        when 'RAISEIF'
          return primitive_fail('RAISEIF operand does not match the nearest EXCEPT pending slot') unless
            args.length == 1 && reg_in_range?(args[0], record) && control['resume_slots'].key?(pc)
          pending = registers[args[0]]
          return primitive_fail('RAISEIF reads a register other than its exact EXCEPT pending-control slot') unless
            pending.is_a?(Hash) && pending['kind'] == 'pending_control' &&
            pending['slot'] == control['resume_slots'].fetch(pc) &&
            pending['handler_target'] == control['resume_targets'].fetch(pc)
        when 'RETURN'
          return primitive_fail('RETURN operand is malformed or outside register file') unless args.length == 1 && reg_in_range?(args[0], record)
          return primitive_fail('RETURN reads env/self, pending control, or an undefined/untrusted register') unless
            args[0] != 1 && primitive_data_fact?(registers[args[0]])
          return_fact = registers.fetch(args[0]).dup
          final_registers = registers.dup
        else
          return primitive_fail("unsupported callback-capable or control-flow opcode #{op.inspect}")
        end

        trace << {'pc' => pc, 'op' => op,
          'write_reg' => %w[ENTER RAISEIF RETURN].include?(op) ? nil : args[0],
          'control_reg' => %w[EXCEPT RAISEIF].include?(op) ? args[0] : nil,
          'fact' => op == 'RETURN' ? return_fact : registers[args[0]]}
        next if op == 'RETURN'

        next_ins = instructions[index + 1]
        return primitive_fail("non-return instruction at PC #{pc} has no validated fallthrough successor") unless next_ins
        next_pc = next_ins['pc']
        return primitive_fail("fallthrough successor #{next_pc.inspect} is not a later instruction PC") unless
          pc_to_index.key?(next_pc) && next_pc > pc
        primitive_merge_successor!(states, next_pc, registers, pc)
        return false if @primitive_error

        # Fresh aggregate/string allocation is the only accepted data operation
        # that can branch to an ensure handler on a runtime exception. The
        # handler receives pre-instruction registers if its result was not committed.
        if %w[STRING HASH ARRAY ARRAY2].include?(op)
          handler = primitive_ensure_handler_for(control, next_pc)
          if handler
            return primitive_fail('exception handler successor is not a later validated instruction PC') unless
              pc_to_index.key?(handler['target']) && handler['target'] > pc
            primitive_merge_successor!(states, handler['target'], incoming, pc)
            return false if @primitive_error
          end
        elsif op == 'RAISEIF'
          handler = primitive_ensure_handler_for(control, next_pc)
          if handler
            return primitive_fail('RAISEIF unwind successor is not a later validated instruction PC') unless
              pc_to_index.key?(handler['target']) && handler['target'] > pc
            primitive_merge_successor!(states, handler['target'], registers, pc)
            return false if @primitive_error
          end
        end
      end

      return primitive_fail('RETURN fact was not reached on the validated normal path') unless return_fact && final_registers
      @primitive_error = nil
      {'complete' => true, 'irep' => record['id'], 'enter_spec' => enter['args'][0],
        'return_reg' => finish['args'][0], 'return_fact' => return_fact,
        'instructions' => trace, 'environment_register_1_never_read' => true,
        'original_self_value_not_read' => true,
        'callback_free_opcode_set' => %w[ENTER LOADNIL LOADTRUE LOADFALSE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 STRING HASH ARRAY ARRAY2 MOVE EXCEPT RAISEIF RETURN],
        'control_flow' => 'forward fallthrough plus validated type-1 ensure catch/unwind edges; explicit branch/jump opcodes, rescue, loops, children, and unmodeled annotations are rejected',
        'ensure_control_proof' => control['summary']}
    end

    def primitive_ensure_control_model(record, instructions, pc_to_index)
      handlers = record.fetch('catch_handlers', [])
      normalized = []
      by_target = {}
      slots_by_target = {}
      register_by_target = {}
      handlers.each_with_index do |handler, index|
        unless handler.is_a?(Hash) && (handler.keys - %w[type begin end target]).empty? &&
            handler['type'].is_a?(Integer) && handler['type'] == 1 &&
            handler['begin'].is_a?(Integer) && handler['end'].is_a?(Integer) && handler['target'].is_a?(Integer)
          primitive_fail('only exact type-1 ensure catch rows with type/begin/end/target fields are supported')
          return nil
        end
        start_pc = handler['begin']; end_pc = handler['end']; target_pc = handler['target']
        unless start_pc >= 0 && start_pc < end_pc && end_pc <= record['ilen'] &&
            pc_to_index.key?(start_pc) && pc_to_index.key?(end_pc) && target_pc == end_pc && pc_to_index.key?(target_pc)
          primitive_fail('ensure catch range/target is outside validated instruction PCs or target differs from end')
          return nil
        end
        target_ins = instructions[pc_to_index.fetch(target_pc)]
        unless target_ins['op'] == 'EXCEPT' && target_ins['args'].length == 1 && reg_in_range?(target_ins['args'][0], record)
          primitive_fail('ensure catch target must be an EXCEPT with one in-range pending register')
          return nil
        end
        unless target_pc > start_pc && target_pc < instructions.last['pc']
          primitive_fail('ensure target must be a forward instruction before the final RETURN')
          return nil
        end
        row = {'type' => 1, 'begin' => start_pc, 'end' => end_pc, 'target' => target_pc,
          'register' => target_ins['args'][0], 'slot' => index + 1}
        if by_target.key?(target_pc)
          primitive_fail('duplicate ensure handler target is ambiguous')
          return nil
        end
        by_target[target_pc] = row
        slots_by_target[target_pc] = index + 1
        register_by_target[target_pc] = target_ins['args'][0]
        normalized << row
      end

      normalized.each_with_index do |outer, index|
        normalized[(index + 1)..].each do |inner|
          overlaps = [outer['begin'], inner['begin']].max < [outer['end'], inner['end']].min
          next unless overlaps
          contains = outer['begin'] <= inner['begin'] && inner['end'] <= outer['end']
          proper = outer['begin'] < inner['begin'] || inner['end'] < outer['end']
          unless contains && proper
            primitive_fail('overlapping ensure catch ranges must be properly nested, ordered outer-first, and non-crossing')
            return nil
          end
        end
      end

      excepts = instructions.select { |ins| ins['op'] == 'EXCEPT' }
      targets = normalized.map { |handler| handler['target'] }
      unless excepts.map { |ins| ins['pc'] }.sort == targets.sort
        primitive_fail('every EXCEPT must be exactly one validated ensure target')
        return nil
      end

      resume_by_target = {}
      normalized.each do |handler|
        index = pc_to_index.fetch(handler['target'])
        register = handler['register']
        finish = instructions[(index + 1)..].find do |ins|
          ins['op'] == 'RAISEIF' && ins['args'].length == 1 && ins['args'][0] == register
        end
        unless finish
          primitive_fail('ensure EXCEPT has no matching later RAISEIF on its pending register')
          return nil
        end
        conflict = instructions[(index + 1)...pc_to_index.fetch(finish['pc'])].any? do |ins|
          ins['op'] == 'EXCEPT' && ins['args'][0] == register
        end
        if conflict || resume_by_target.value?(finish['pc'])
          primitive_fail('ensure EXCEPT/RAISEIF pairing is ambiguous for a reused pending register')
          return nil
        end
        resume_by_target[handler['target']] = finish['pc']
      end

      resume_slots = {}
      resume_targets = {}
      instructions.each_with_index do |ins, index|
        next unless ins['op'] == 'RAISEIF'
        unless ins['args'].length == 1 && reg_in_range?(ins['args'][0], record)
          primitive_fail('RAISEIF operand must be one in-range pending register')
          return nil
        end
        previous = instructions[0...index].reverse.find do |prior|
          prior['op'] == 'EXCEPT' && prior['args'][0] == ins['args'][0]
        end
        handler = previous && by_target[previous['pc']]
        unless handler && resume_by_target[handler['target']] == ins['pc']
          primitive_fail('RAISEIF does not match the nearest preceding same-register EXCEPT and query pending slot')
          return nil
        end
        resume_slots[ins['pc']] = handler['slot']
        resume_targets[ins['pc']] = handler['target']
      end
      unless resume_slots.length == normalized.length
        primitive_fail('ensure handler and RAISEIF pending-slot counts differ')
        return nil
      end

      {'handlers' => normalized, 'by_target' => by_target, 'slots_by_target' => slots_by_target,
        'register_by_target' => register_by_target, 'resume_slots' => resume_slots,
        'resume_targets' => resume_targets,
        'summary' => {'catch_handler_count' => normalized.length,
          'catch_handlers' => normalized.map { |row| row.slice('type', 'begin', 'end', 'target', 'register', 'slot') },
          'resume_pc_by_target' => resume_by_target.sort.to_h,
          'pending_slot_model' => 'catch table index + 1; RAISEIF must use the nearest preceding same-register EXCEPT paired with its exact target'}}
    end

    def primitive_ensure_handler_for(control, next_pc)
      control.fetch('handlers').reverse.find do |handler|
        next_pc > handler['begin'] && next_pc <= handler['end']
      end
    end

    def primitive_data_fact?(fact)
      fact.is_a?(Hash) && !%w[untrusted_guest_input pending_control ambiguous_control].include?(fact['kind']) &&
        fact['input_free'] != false
    end

    def primitive_merge_successor!(states, target_pc, successor_state, source_pc)
      unless target_pc.is_a?(Integer) && target_pc > source_pc
        primitive_fail("control-flow successor #{target_pc.inspect} is not strictly forward from PC #{source_pc}")
        return false
      end
      current = states[target_pc]
      states[target_pc] = current ? primitive_join_register_states(current, successor_state) : successor_state.dup
      true
    end

    def primitive_join_register_states(left, right)
      (left.keys & right.keys).to_h do |register|
        a = left.fetch(register); b = right.fetch(register)
        joined = if a == b
          a.dup
        elsif a['kind'] == 'pending_control' && b['kind'] == 'pending_control' && a['slot'] == b['slot'] && a['handler_target'] == b['handler_target']
          a.dup
        elsif primitive_data_fact?(a) && primitive_data_fact?(b)
          {'kind' => 'proven_value_union', 'input_free' => true}
        else
          {'kind' => 'ambiguous_control', 'input_free' => false}
        end
        [register, joined]
      end
    end

    def integer_load_args_valid?(op, args, record)
      return false unless args[0].is_a?(Integer) && reg_in_range?(args[0], record)
      case op
      when 'LOADI8' then args.length == 2 && args[1].is_a?(Integer) && args[1].between?(-128, 255)
      when 'LOADINEG' then args.length == 2 && args[1].is_a?(Integer) && args[1].between?(0, 255)
      when 'LOADI16' then args.length == 2 && args[1].is_a?(Integer) && args[1].between?(-32768, 65535)
      when 'LOADI32' then args.length == 3 && args[1].is_a?(Integer) && args[1].between?(0, 65535) && args[2].is_a?(Integer) && args[2].between?(0, 65535)
      else false
      end
    end

    def reg_in_range?(register, record)
      register.is_a?(Integer) && register >= 0 && register < record['nregs']
    end

    def range_proven?(registers, start, length)
      length.zero? || (start...(start + length)).all? do |reg|
        reg != 1 && primitive_data_fact?(registers[reg])
      end
    end

    def primitive_fail(message)
      @primitive_error = message
      false
    end

    def mapping_targets
      @mapping_errors = []
      pairs = []
      %w[methods core_methods].each do |source|
        mapping = @snapshot.fetch(source, {})
        unless mapping.is_a?(Hash)
          @mapping_errors << "#{source} mapping table is malformed"
          next
        end
        mapping.each do |selector, target|
          unless selector.is_a?(String) && selector.include?('#') &&
              !selector.split('#', 2).any?(&:empty?)
            @mapping_errors << "#{source} contains a malformed method key #{selector.inspect}"
            next
          end
          owner = selector.split('#', 2).first
          unless @snapshot.fetch('classes', {}).is_a?(Hash) && @snapshot.fetch('classes', {}).key?(owner)
            @mapping_errors << "#{source} method owner #{owner.inspect} has no class metadata"
          end
          unless target.is_a?(Integer) && target >= 0 && @ireps.key?(target)
            @mapping_errors << "#{source} mapping #{selector} has invalid or missing target IREP #{target.inspect}"
          end
          pairs << [owner, target]
        end
      end
      pairs.uniq
    end

    def preserved_roots(lookup, entry)
      errors = []
      owners = Set.new
      irep_roots = Set.new
      classes = @snapshot.fetch('classes', {})
      objects = @snapshot.fetch('objects', [])
      owners.merge(Array(lookup['lookup_order']))
      owners << @snapshot.dig('objects')&.find { |row| row['id'] == @snapshot['root_app_id'] }&.fetch('class', nil)
      owners.delete(nil)
      classes.each do |name, row|
        if row.is_a?(Hash) && row['builtin'] == true
          owners << name
        elsif row.is_a?(Hash) && Array(row['native_methods']).any?
          owners << name
        end
      end
      objects.each do |object|
        next unless object.is_a?(Hash)
        owners << object['class'] if object['kind'] != 'ClassRef' && object['class'].is_a?(String)
        owners << object['singleton_class'] if object['singleton_class'].is_a?(String)
        if object['kind'] == 'Closure'
          id = object['irep']
          errors << 'saved closure has a malformed/missing IREP root' unless id.is_a?(Integer) && @ireps.key?(id)
          irep_roots << id if id.is_a?(Integer) && @ireps.key?(id)
          irep_roots.merge(referenced_irep_ids(object, Set.new, errors))
        elsif object['kind'] == 'Env'
          id = object['scope_irep']
          errors << 'saved closure environment has a malformed/missing scope IREP' unless id.is_a?(Integer) && @ireps.key?(id)
          irep_roots << id if id.is_a?(Integer) && @ireps.key?(id)
        end
        method_value = object['method_value']
        if object.key?('method_value')
          valid_descriptor = method_value.is_a?(Hash) && method_value['owner'].is_a?(String) &&
            classes.key?(method_value['owner']) && method_value['selector'].is_a?(String) &&
            method_value['irep'].is_a?(Integer)
          unless valid_descriptor
            errors << "saved Method-value object #{object['id'].inspect} has a malformed descriptor"
          else
            owners << method_value['owner']
            target = method_value['irep']
            if target >= 0 && @ireps.key?(target)
              irep_roots << target
            elsif target == -3 && method_value['native'] == true && method_value['native_target'].is_a?(String)
              # Native Method values are covered by the preserved owner/native-alias tables.
            elsif target == -7 && method_value['missing_proxy'] == true
              # Missing-method proxies may re-enter method_missing or respond_to_missing?.
            else
              errors << "saved Method-value object #{object['id'].inspect} has invalid IREP/native sentinel #{target.inspect}"
            end
          end
        end
      end
      method_closures = @snapshot.fetch('method_closures', {})
      unless method_closures.is_a?(Hash)
        errors << 'method closure table is malformed'
        method_closures = {}
      end
      method_closures.each do |selector, value|
        owner = selector_owner(selector, 'method_closures', errors)
        owners << owner if owner
        object_id = value.is_a?(Hash) && value['ref']
        closure = objects.find { |object| object.is_a?(Hash) && object['id'] == object_id }
        unless object_id.is_a?(Integer) && closure && closure['kind'] == 'Closure'
          errors << "method closure root #{selector} has a malformed/missing Closure object"
          next
        end
        irep_roots << closure['irep'] if closure['irep'].is_a?(Integer) && @ireps.key?(closure['irep'])
        irep_roots.merge(referenced_irep_ids(closure, Set.new, errors))
      end
      @snapshot.fetch('aot_lookup_methods', {}).each do |selector, id|
        owner = selector_owner(selector, 'aot_lookup_methods', errors)
        owners << owner if owner
        errors << "AOT lookup root #{selector} has an invalid target" unless id.is_a?(Integer) && id >= 0 && @ireps.key?(id)
        irep_roots << id if id.is_a?(Integer) && id >= 0
      end
      @snapshot.fetch('method_native_aliases', {}).each do |selector, row|
        owner = selector_owner(selector, 'method_native_aliases', errors)
        owners << owner if owner
        unless row.is_a?(Hash) && row['owner'].is_a?(String) && row['name'].is_a?(String)
          errors << "native alias root #{selector} is malformed"
          next
        end
        owners << row['owner']
      end
      helper_ids = []
      @snapshot.fetch('core_fixed_definitions', {}).each do |name, row|
        unless row.is_a?(Hash) && row['id'].is_a?(Integer) && row['id'] >= 0 && @ireps.key?(row['id']) && row['owner'].is_a?(String)
          errors << "fixed helper #{name} is malformed"
          next
        end
        owners << row['owner']
        helper_ids << row['id']
      end
      enum_ids = []
      @snapshot.fetch('native_enum_step_definitions', {}).each do |name, id|
        unless id.is_a?(Integer) && id >= 0 && @ireps.key?(id)
          errors << "native enumerator helper #{name} has an invalid target"
          next
        end
        owners << name.split('#', 2).first if name.is_a?(String) && name.include?('#')
        enum_ids << id
      end
      source = @snapshot.fetch('source_loader', {})
      unless source.is_a?(Hash)
        errors << 'source-loader metadata is malformed'
        source = {}
      end
      source.fetch('source_roots', {}).each do |path, id|
        next unless Array(@structural_manifest.dig('autoload_root_ledger', 'retained_target_ireps')).include?(id)
        unless id.is_a?(Integer) && @ireps.key?(id)
          errors << "source loader root #{path} has an invalid IREP"
          next
        end
        irep_roots << id
      end
      owners.compact.each { |owner| errors << "preserved runtime owner #{owner} has no class metadata" unless classes.key?(owner) }
      owners.delete_if { |owner| !classes.key?(owner) }
      all_target_ids = mapping_targets.filter_map do |owner, id|
        id if owners.include?(owner) && id.is_a?(Integer) && id >= 0
      end.to_set
      mapping_targets.each do |owner, id|
        next unless owners.include?(owner)
        errors << "preserved owner #{owner} has negative or invalid method target #{id.inspect}" unless id.is_a?(Integer) && id >= 0 && @ireps.key?(id)
      end
      helper_ids.each { |id| irep_roots << id }
      enum_ids.each { |id| irep_roots << id }
      method_value_count = objects.count do |object|
        descriptor = object['method_value']
        descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep'] >= 0
      end
      closure_count = objects.count { |object| object['kind'] == 'Closure' }
      fixed_count = @snapshot.fetch('core_fixed_definitions', {}).length
      enum_count = @snapshot.fetch('native_enum_step_definitions', {}).length
      root_owner_count = owners.length
      protected_roots = @baseline - mapping_targets.filter_map { |_owner, id| id if id.is_a?(Integer) && id >= 0 }.to_set
      irep_roots.merge(protected_roots)
      irep_roots.merge(all_target_ids)
      {
        'complete' => errors.empty?, 'errors' => errors,
        'owners' => owners,
        'ireps' => irep_roots,
        'preserved_root_ireps' => irep_roots.to_a.sort,
        'preserved_helper_ireps' => (helper_ids + enum_ids).uniq.sort,
        'preserved_extra_owner_count' => [root_owner_count - Array(lookup['lookup_order']).length, 0].max,
        'preserved_extra_owner_sample' => (owners.to_a - Array(lookup['lookup_order'])).sort.first(64),
        'closure_count' => closure_count, 'method_value_count' => method_value_count,
        'fixed_helper_count' => fixed_count, 'native_enum_helper_count' => enum_count
      }
    end

    def selector_owner(selector, table, errors)
      unless selector.is_a?(String) && selector.include?('#')
        errors << "#{table} has malformed selector #{selector.inspect}"
        return nil
      end
      selector.split('#', 2).first
    end

    def valid_catalog_ids?
      objects = @snapshot.fetch('objects', [])
      classes = @snapshot.fetch('classes', {})
      records = @snapshot.fetch('ireps', [])
      return false unless objects.is_a?(Array) && classes.is_a?(Hash) && records.is_a?(Array)
      object_ids = objects.map { |row| row.is_a?(Hash) ? row['id'] : nil }
      class_ids = classes.values.map { |row| row.is_a?(Hash) ? row['id'] : nil }
      irep_ids = records.map { |row| row.is_a?(Hash) ? row['id'] : nil }
      all = [object_ids, class_ids, irep_ids]
      all.all? do |ids|
        ids.all? { |id| id.is_a?(Integer) && id >= 0 && id <= 0xffff_ffff } && ids.uniq.length == ids.length
      end && @snapshot['root_app_id'].is_a?(Integer) && @snapshot['root_app_id'].between?(0, 0xffff_ffff)
    end

    def referenced_irep_ids(value, into = Set.new, errors = nil)
      case value
      when Hash
        value.each do |key, child|
          if %w[irep irep_id scope_irep].include?(key.to_s)
            if child.is_a?(Integer) && child >= 0 && @ireps.key?(child)
              into << child
            elsif errors
              errors << "saved callable has malformed/missing #{key} IREP #{child.inspect}"
            end
          end
          referenced_irep_ids(child, into, errors)
        end
      when Array
        value.each { |child| referenced_irep_ids(child, into, errors) }
      end
      into
    end

    def close_structural_edges(seed)
      retained = Set.new(seed)
      available = @ireps.keys.to_set
      queue = retained.to_a
      active = Set.new
      visited = Set.new
      visit = lambda do |id, ancestry|
        return if visited.include?(id)
        raise ArgumentError, "retained IREP #{id.inspect} is missing" unless id.is_a?(Integer) && available.include?(id)
        raise ArgumentError, "retained IREP child/fixed graph contains a cycle at #{id}" if ancestry.include?(id)
        record = @ireps.fetch(id)
        children = record.fetch('children', [])
        raise ArgumentError, "IREP #{id} child table is malformed" unless children.is_a?(Array) && children.all? { |child| child.is_a?(Integer) }
        fixed = record.fetch('instructions', []).filter_map do |instruction|
          next unless instruction.is_a?(Hash)
          target = instruction.dig('core_fixed', 'id')
          target if target
        end
        (children + fixed).each do |child|
          raise ArgumentError, "IREP #{id} has invalid structural child/fixed target #{child.inspect}" unless child.is_a?(Integer) && available.include?(child)
          retained << child
          visit.call(child, ancestry | [id])
        end
        visited << id
      end
      queue.each { |id| visit.call(id, Set.new) }
      retained
    end
  end
end
