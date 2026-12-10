# frozen_string_literal: true

require 'set'
require_relative 'opcodes'
require_relative 'callable_body_closure'
require_relative 'handler_free_prefix'
require_relative 'closure_values'
require_relative 'generic_reachability'
require_relative 'native_call_frame_effects'

module ChiburuPrototype
  # Candidate-only intraprocedural flow for values used as explicit block
  # operands. The result proves only the physical value kinds at one supplied
  # operand register; it never authorizes selection, retention, or deletion.
  class BlockArgumentFlow
    VERSION = 'block-argument-flow-restart121'.freeze
    # In the active runtime, vm_closure creates physical kind 10,
    # vm_native_proc creates physical kind 14, and the Object#send wrapper
    # accepts either after to_proc coercion.
    NIL_KIND = 0
    VM_CLOSURE_KIND = 10
    VM_NATIVE_PROC_KIND = 14
    SAFE_BLOCK_KINDS = [NIL_KIND, VM_CLOSURE_KIND, VM_NATIVE_PROC_KIND].freeze
    BooleanTruth = Struct.new(:value, keyword_init:true)
    MAX_WORK_STEPS = 100_000

    SEND_OPS = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    CALLBACK_BARRIER_OPS = (SEND_OPS + GenericReachability::IMPLICIT.keys +
      GenericReachability::MUTABLE_WORLD + %w[
        GETCONST GETMCNST CALL SUPER CORECALL CORESELF FIXEDCALL FIXEDSELF
        FIXEDCALLB FIXEDSELFB HASH HASHADD HASHCAT RESCUE
      ]).uniq.freeze
    DEST_A_OPS = %w[
      LOADL LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4
      LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE
      LOADFALSE GETGV GETSV GETIV GETCV GETCONST GETMCNST GETUPVAR GETIDX GETIDX0
      SETIDX SSEND SSEND0 SSENDB SEND SEND0 SENDB BLKCALL SUPER ARGARY KEY_P KARG
      EXCEPT MATCHERR BLKPUSH ADD ADDI SUB SUBI ADDILV SUBILV MUL DIV EQ LT
      LE GT GE ARRAY ARRAY2 ARYCAT ARYPUSH ARYSPLAT AREF ASET APOST INTERN SYMBOL
      STRING STRCAT HASH HASHADD HASHCAT LAMBDA BLOCK METHOD OCLASS CLASS MODULE
      EXEC DEF TDEF SDEF SCLASS TCLASS
    ].freeze
    NO_DEST_OPS = %w[
      NOP ENTER JMP JMPIF JMPNOT JMPNIL JMPUW RAISEIF DEBUG RETURN RETURN_BLK
      RETSELF RETNIL RETTRUE RETFALSE BREAK STOP SETGV SETSV SETIV SETCV SETCONST
      SETMCNST SETUPVAR ALIAS UNDEF KEYEND
    ].freeze
    FORMAT_LENGTHS = {
      'Z' => 0, 'B' => 1, 'BB' => 2, 'BBB' => 3, 'BS' => 2,
      'BSS' => 3, 'S' => 1, 'W' => 1
    }.freeze

    Result = Struct.new(:supported, :irep_id, :pc, :operand_register,
      :possible_kinds, :reason, :source_bound_entry, :entry_shape_validated,
      :entry_block_register, :site_scope, keyword_init: true) do
      def supported? = supported == true

      def to_h
        {
          'version' => BlockArgumentFlow::VERSION,
          'supported' => supported?,
          'site' => {'irep' => irep_id, 'pc' => pc,
            'operand_register' => operand_register},
          'possible_kinds' => possible_kinds&.dup,
          'reason' => reason,
          'source_bound_entry' => source_bound_entry == true,
          'entry_shape_validated' => entry_shape_validated == true,
          'entry_block_register' => entry_block_register,
          'site_scope' => site_scope
        }
      end
    end

    ReachabilityResult = Struct.new(:supported, :reachable_indices, :entry_block_register,
      :block_presence, :reason, keyword_init: true) do
      def supported? = supported == true
      def to_h
        {'version'=>'block-presence-v123', 'supported'=>supported?,
          'reachable_indices'=>reachable_indices, 'entry_block_register'=>entry_block_register,
          'block_presence'=>block_presence, 'reason'=>reason, 'candidate_only'=>true,
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
    end

    # The consumer must authenticate the call entry separately. nil means TOP;
    # the two finite values describe only an ordinary Ruby call's block slot.
    def dispatch_presence(record:, instruction:, source_bound_entry: false,
                          entry_block_presence: nil, preserve_callback_locals: false)
      return nil unless source_bound_entry == true && record.is_a?(Hash)
      canonical = @records[record['id']]
      resolved = canonical && resolve_site(canonical, instruction)
      return nil unless @catalog_valid && resolved && valid_instruction_operands?(canonical, resolved.last)
      row = resolved.last
      return nil if row['core_fixed'] || row['core_operation']
      return 'known_nil' if %w[SEND SEND0 SSEND SSEND0].include?(row['op'])
      return nil unless %w[SENDB SSENDB].include?(row['op']) && row['args'][2].between?(0,14)
      result = prove(record: canonical, instruction: row,
        operand_register: explicit_block_operand_register(row), source_bound_entry: true,
        entry_block_presence: entry_block_presence, preserve_callback_locals: preserve_callback_locals)
      return nil unless result.supported?
      return 'known_nil' if result.possible_kinds == [NIL_KIND]
      return 'known_non_nil' if !result.possible_kinds.include?(NIL_KIND)
      nil
    rescue StandardError
      nil
    end

    def entry_reachability(record:, block_presence:, source_bound_entry: false, preserve_callback_locals: false, current_block_query_bound: false)
      canonical = record.is_a?(Hash) && @records[record['id']]
      prove(record: record, instruction: canonical && canonical['instructions']&.first,
        operand_register: 0, source_bound_entry: source_bound_entry,
        entry_block_presence: block_presence, reachability_only: true,
        current_block_query_bound:current_block_query_bound, preserve_callback_locals: preserve_callback_locals)
    end

    def initialize(snapshot)
      @snapshot = snapshot
      rows = snapshot.is_a?(Hash) && snapshot['ireps'].is_a?(Array) ? snapshot['ireps'] : nil
      @records = {}
      @catalog_valid = rows.is_a?(Array)
      if rows
        rows.each do |record|
          unless record.is_a?(Hash) && record['id'].is_a?(Integer) && !@records.key?(record['id'])
            @catalog_valid = false
            next
          end
          @records[record['id']] = record
        end
      end
      @cfg = CallableBodyClosure.new(snapshot.is_a?(Hash) ? snapshot : {'ireps' => []})
      @prefix = HandlerFreePrefix.new(snapshot.is_a?(Hash) ? snapshot : {'ireps' => []})
    rescue StandardError
      @records = {}
      @catalog_valid = false
      @cfg = nil
      @prefix = nil
    end

    # `operand_register` is supplied by the caller after identifying the real
    # block operand at `instruction`. source_bound_entry is opt-in because its
    # meaning depends on the caller's separately validated runtime boundary.
    def prove(record:, instruction:, operand_register:, source_bound_entry: false,
              noncallback_constant_sites: [], entry_block_presence: nil,
              reachability_only: false, preserve_callback_locals: false, current_block_query_bound: false)
      record_id = record.is_a?(Hash) ? record['id'] : record
      canonical = record_id.is_a?(Integer) ? @records[record_id] : nil
      return unsupported(record_id, instruction, operand_register, 'IREP catalog is missing or malformed') unless
        @catalog_valid && canonical && @cfg && @prefix

      site = resolve_site(canonical, instruction)
      return unsupported(record_id, instruction, operand_register, 'site instruction is missing or does not match this IREP') unless site
      index, row = site
      return unsupported(record_id, row, operand_register, 'operand register is malformed') unless
        valid_register?(operand_register, canonical['nregs'])
      finite_entry = %w[known_nil known_non_nil].include?(entry_block_presence)
      if (!entry_block_presence.nil? && !finite_entry) ||
          (finite_entry && source_bound_entry != true) || (reachability_only && !finite_entry)
        return unsupported(record_id, row, operand_register, 'finite block entry lacks a validated source-bound context')
      end
      encoded_operand = reachability_only ? operand_register : explicit_block_operand_register(row)
      return unsupported(record_id, row, operand_register, 'site does not encode an explicit block operand') unless
        !encoded_operand.nil?
      return unsupported(record_id, row, operand_register,
        'supplied register does not match the encoded block operand') unless
        encoded_operand == operand_register

      cfg = @cfg.analyze_record(canonical)
      if reachability_only && !cfg.complete?
        return unsupported(record_id, row, operand_register, 'block entry reachability requires a complete handler-free CFG')
      end

      frame = validate_frame(canonical)
      return unsupported(record_id, row, operand_register, frame[:reason]) unless frame[:valid]
      operand_reason = validate_operand_tables(canonical,
        reject_unmodeled_control_flow: cfg.complete?,
        allow_handler_free_unwind: source_bound_entry == true && preserve_callback_locals == true &&
          NativeCallFrameEffects.reviewed?)
      return unsupported(record_id, row, operand_register, operand_reason) if operand_reason

      child_writes = child_setupvar_census(canonical)
      return unsupported(record_id, row, operand_register, child_writes[:reason]) unless child_writes[:valid]

      site_scope = nil
      prefix_region = nil
      if cfg.complete?
        reachable_indices = cfg.reachable_indices.to_set
      else
        prefix_region = @prefix.analyze(canonical)
        site_scope = prefix_region.site_receipt(row.fetch('pc'))
        return unsupported(record_id, row, operand_register,
          "IREP control-flow graph is incomplete and site is outside the validated handler-free prefix: #{prefix_region.failure_reason || 'site is protected or unreachable'}",
          site_scope: site_scope) unless site_scope
        reachable_indices = prefix_region.reachable_indices
      end
      return unsupported(record_id, row, operand_register,
        cfg.complete? ? 'IREP has no reachable instructions' : 'handler-free prefix has no reachable instructions',
        site_scope: site_scope) if reachable_indices.empty?
      if !cfg.complete? && reachable_indices.any? do |reachable_index|
          %w[JMPUW STOP].include?(canonical.fetch('instructions').fetch(reachable_index).fetch('op'))
        end
        return unsupported(record_id, row, operand_register,
          'handler-free prefix contains reachable nonlocal-unwind or stop control flow',
          site_scope: site_scope)
      end

      constant_exemptions = validate_noncallback_constant_sites(canonical, noncallback_constant_sites)
      if constant_exemptions[:error]
        return unsupported(record_id, row, operand_register, constant_exemptions[:error],
          site_scope: site_scope)
      end

      entry = source_bound_entry == true ? entry_shape(canonical) : {valid: false, register: nil}
      if source_bound_entry == true && entry[:error]
        return unsupported(record_id, row, operand_register, entry[:error],
          source_bound_entry: true, entry_block_register: entry[:register], site_scope: site_scope)
      end

      if finite_entry
        unless entry[:valid] && entry[:register] && !child_writes[:registers].include?(entry[:register])
          return unsupported(record_id, row, operand_register, 'finite entry block slot is absent or captured by a writer')
        end
        entry = entry.merge(kinds: entry_block_presence == 'known_nil' ? [NIL_KIND] :
          [VM_CLOSURE_KIND, VM_NATIVE_PROC_KIND])
      end

      by_pc = canonical.fetch('instructions').each_with_index.to_h { |candidate, i| [candidate.fetch('pc'), i] }
      by_pc[canonical.fetch('ilen')] = canonical.fetch('instructions').length
      successors = {}
      if cfg.complete?
        reachable_indices.each do |reachable_index|
          edges = @cfg.send(:successors, canonical, reachable_index, by_pc)
          return unsupported(record_id, row, operand_register, 'validated CFG successor lookup failed',
            site_scope: site_scope) if edges[:error]
          successors[reachable_index] = edges.fetch(:indices).select { |target| reachable_indices.include?(target) }
        end
      else
        current_receipt = prefix_region.site_receipt(row.fetch('pc'))
        return unsupported(record_id, row, operand_register,
          'handler-free prefix changed while constructing the block-flow graph',
          site_scope: current_receipt) unless current_receipt == site_scope
        successors = prefix_region.successors
      end

      initial = Array.new(canonical.fetch('nregs'))
      incoming = {0 => initial}
      queue = [0]
      queued = Set[0]
      steps = 0

      while (current = queue.shift)
        queued.delete(current)
        steps += 1
        return unsupported(record_id, row, operand_register, 'block provenance worklist budget exceeded',
          site_scope: site_scope) if steps > MAX_WORK_STEPS

        state = incoming.fetch(current)
        current_row = canonical.fetch('instructions').fetch(current)
        output = transfer(canonical, current_row, state,
          source_bound_entry == true, entry, constant_exemptions.fetch(:sites),
          child_writes[:registers], preserve_callback_locals)
        if reachability_only && finite_entry && current_block_query_bound == true &&
            %w[SSEND SSEND0].include?(current_row['op']) &&
            (current_row['op']=='SSEND0' || current_row['args'][2]==0) &&
            canonical['symbols'][current_row['args'][1]]=='block_given?' &&
            !current_row.key?('core_operation') && !current_row.key?('core_fixed')
          output[current_row['args'][0]]=BooleanTruth.new(value:entry_block_presence=='known_non_nil').freeze
        end
        next_indices = successors.fetch(current, [])
        if finite_entry
          next_indices = block_branch_successors(canonical, current, state, by_pc, next_indices)
        end
        next_indices.each do |target|
          next unless reachable_indices.include?(target)
          joined = incoming.key?(target) ? join_states(incoming.fetch(target), output) : output
          next if states_equal?(incoming[target], joined)
          incoming[target] = joined
          unless queued.include?(target)
            queue << target
            queued << target
          end
        end
      end

      if reachability_only
        return ReachabilityResult.new(supported: true,
          reachable_indices: incoming.keys.sort.freeze, entry_block_register: entry[:register],
          block_presence: entry_block_presence, reason: nil).freeze
      end

      state = incoming[index]
      return unsupported(record_id, row, operand_register, 'site is unreachable in the validated CFG',
        source_bound_entry: source_bound_entry == true,
        entry_shape_validated: entry[:valid] == true, entry_block_register: entry[:register],
        site_scope: site_scope) unless state

      kinds = state.fetch(operand_register)
      return unsupported(record_id, row, operand_register,
        'operand is not a known safe block value on every incoming path',
        source_bound_entry: source_bound_entry == true,
        entry_shape_validated: entry[:valid] == true, entry_block_register: entry[:register],
        site_scope: site_scope) unless
        kinds.is_a?(Set) && !kinds.empty? && (kinds - SAFE_BLOCK_KINDS.to_set).empty?

      Result.new(supported: true, irep_id: record_id, pc: row.fetch('pc'),
        operand_register: operand_register, possible_kinds: kinds.to_a.sort.freeze,
        reason: nil, source_bound_entry: source_bound_entry == true,
        entry_shape_validated: entry[:valid] == true,
        entry_block_register: entry[:register], site_scope: site_scope).freeze
    rescue StandardError => error
      unsupported(record.is_a?(Hash) ? record['id'] : record, instruction,
        operand_register, "block provenance failed closed: #{error.class}",
        source_bound_entry: source_bound_entry == true)
    end

    private

    def resolve_site(record, instruction)
      pc = instruction.is_a?(Hash) ? instruction['pc'] : instruction
      return nil unless pc.is_a?(Integer)
      index = record.fetch('instructions').index { |candidate| candidate.is_a?(Hash) && candidate['pc'] == pc }
      return nil unless index
      row = record.fetch('instructions').fetch(index)
      return nil if instruction.is_a?(Hash) &&
        (instruction['op'] != row['op'] || instruction['args'] != row['args'])
      [index, row]
    rescue StandardError
      nil
    end

    def validate_frame(record)
      nregs = record['nregs']
      nlocals = record['nlocals']
      valid = nregs.is_a?(Integer) && nregs.positive? && nregs <= 65_535 &&
        nlocals.is_a?(Integer) && nlocals.positive? && nlocals <= nregs
      {valid: valid, reason: valid ? nil : 'IREP register/local frame shape is malformed'}
    end

    def validate_operand_tables(record, reject_unmodeled_control_flow: true, allow_handler_free_unwind: false)
      instructions = record['instructions']
      symbols = record['symbols']
      pool = record['pool']
      return 'symbol or literal-pool table is malformed' unless symbols.is_a?(Array) && pool.is_a?(Array)

      instructions.each do |row|
        return 'nonlocal unwind or stop control flow is not modeled' if
          reject_unmodeled_control_flow && (row['op'] == 'STOP' ||
            row['op'] == 'JMPUW' && !(allow_handler_free_unwind && record['catch_handlers'] == []))
        return 'instruction operand format is malformed' unless valid_instruction_operands?(record, row)
      end
      nil
    rescue StandardError
      'instruction operand validation failed closed'
    end

    # Child SETUPVAR reachability does not depend on child normal-flow CFG
    # closure: an ensure handler still contains lexical writes that can run at
    # a callback boundary. Validate its complete static instruction shape and
    # operands while allowing exception/unwind control flow to remain open.
    def validate_static_child_operands(record)
      structural_error = @cfg.send(:validate_record, record)
      return structural_error if structural_error
      symbols = record['symbols']
      pool = record['pool']
      return 'symbol or literal-pool table is malformed' unless symbols.is_a?(Array) && pool.is_a?(Array)
      return 'instruction operand format is malformed' unless
        record.fetch('instructions').all? { |row| valid_instruction_operands?(record, row) }
      nil
    rescue StandardError
      'static child instruction validation failed closed'
    end

    def valid_instruction_operands?(record, row)
      return false unless row.is_a?(Hash) && row['op'].is_a?(String) && row['args'].is_a?(Array) &&
        row['args'].all? { |arg| arg.is_a?(Integer) }
      format = Chiburu::OPCODES.find { |name, _| name == row['op'] }&.last
      return false unless format && FORMAT_LENGTHS[format] == row['args'].length
      args = row['args']
      nregs = record['nregs']
      return false unless nregs.is_a?(Integer) && nregs.positive?

      if DEST_A_OPS.include?(row['op'])
        return false unless valid_register?(args[0], nregs)
      end
      case row['op']
      when 'MOVE'
        valid_register?(args[0], nregs) && valid_register?(args[1], nregs)
      when 'LOADL', 'STRING'
        valid_register?(args[0], nregs) && args[1] >= 0 && args[1] < record.fetch('pool').length
      when 'LOADSYM', 'GETGV', 'SETGV', 'GETSV', 'SETSV', 'GETIV', 'SETIV',
           'GETCV', 'SETCV', 'GETCONST', 'SETCONST', 'GETMCNST'
        valid_register?(args[0], nregs) && args[1] >= 0 && args[1] < record.fetch('symbols').length
      when 'SETMCNST'
        valid_register?(args[0], nregs) && valid_register?(args[0] + 1, nregs) &&
          args[1] >= 0 && args[1] < record.fetch('symbols').length
      when 'GETIDX'
        valid_register?(args[0], nregs) && valid_register?(args[0] + 1, nregs)
      when 'GETIDX0'
        valid_register?(args[0], nregs) && valid_register?(args[1], nregs)
      when 'SETIDX'
        valid_register?(args[0], nregs) && valid_register?(args[0] + 1, nregs) &&
          valid_register?(args[0] + 2, nregs)
      when 'SEND', 'SENDB', 'SSEND', 'SSENDB'
        valid_send_operands?(record, row)
      when 'SEND0', 'SSEND0'
        valid_register?(args[0], nregs) && args[1] >= 0 && args[1] < record.fetch('symbols').length
      when 'BLKCALL'
        count = args[1]
        count >= 0 && count < nregs && valid_register?(args[0], nregs) &&
          (1..count).all? { |offset| valid_register?(args[0] + offset, nregs) }
      when 'SUPER'
        count = args[1]
        return false unless count.between?(0,255) && valid_register?(args[0],nregs)
        # vm_object_super reads one packed Array/sentinel when low bits are 15.
        # Other layouts use the same positional/keyword words as SEND.
        positional=count & 15
        keywords=(count >> 4) & 15
        words=positional == 15 ? 1 : positional + (keywords == 15 ? 1 : keywords * 2)
        (1..words).all? { |offset| valid_register?(args[0] + offset,nregs) }
      when 'BLOCK', 'LAMBDA', 'METHOD', 'EXEC'
        valid_register?(args[0], nregs) && args[1] >= 0 && args[1] < record.fetch('children').length
      when 'TDEF', 'SDEF'
        valid_register?(args[0], nregs) && args[1] >= 0 && args[1] < record.fetch('symbols').length &&
          args[2] >= 0 && args[2] < record.fetch('children').length
      when 'GETUPVAR'
        valid_register?(args[0], nregs) && args[1].positive? && args[2] >= 0
      when 'SETUPVAR'
        valid_register?(args[0], nregs) && args[1].positive? && args[2] >= 0
      when 'JMPIF', 'JMPNOT', 'JMPNIL', 'RETURN', 'RETURN_BLK', 'BREAK', 'RAISEIF'
        valid_register?(args[0], nregs)
      when 'RESCUE'
        valid_register?(args[0], nregs) && valid_register?(args[1], nregs)
      when 'CLASS', 'MODULE', 'DEF'
        valid_register?(args[0], nregs) && args[1] >= 0 && args[1] < record.fetch('symbols').length
      when 'ALIAS'
        args.all? { |symbol| symbol >= 0 && symbol < record.fetch('symbols').length }
      when 'UNDEF'
        args[0] >= 0 && args[0] < record.fetch('symbols').length
      when 'ENTER'
        args[0].between?(0, 0x00ff_ffff)
      else
        args.each_with_index.all? do |arg, i|
          if DEST_A_OPS.include?(row['op']) && i.zero?
            valid_register?(arg, nregs)
          else
            true
          end
        end
      end
    rescue StandardError
      false
    end

    def valid_send_operands?(record, row)
      args = row.fetch('args')
      a, symbol_index, callinfo = args
      nregs = record.fetch('nregs')
      return false unless valid_register?(a, nregs) && symbol_index >= 0 &&
        symbol_index < record.fetch('symbols').length && callinfo.between?(0, 255)
      positional = callinfo & 15
      keywords = (callinfo >> 4) & 15
      positional_offsets = positional == 15 ? [1] : (1..positional).to_a
      inline_positional = positional == 15 ? 1 : positional
      keyword_base = 1 + inline_positional
      keyword_offsets = if keywords == 15
        [keyword_base]
      else
        (keyword_base...(keyword_base + keywords * 2)).to_a
      end
      block_offset = 1 + inline_positional + (keywords == 15 ? 1 : keywords * 2)
      block_offsets = %w[SENDB SSENDB].include?(row['op']) ? [block_offset] : []
      (positional_offsets + keyword_offsets + block_offsets).all? do |offset|
        valid_register?(a + offset, nregs)
      end
    end

    def explicit_block_operand_register(instruction)
      return nil unless %w[SENDB SSENDB].include?(instruction['op'])
      a, _symbol_index, callinfo = instruction.fetch('args')
      positional = callinfo & 15
      keywords = (callinfo >> 4) & 15
      a + 1 + (positional == 15 ? 1 : positional) + (keywords == 15 ? 1 : keywords * 2)
    rescue StandardError
      nil
    end

    def entry_shape(record)
      instructions = record.fetch('instructions')
      first = instructions.first
      unless first && first['op'] == 'ENTER' && first['args'].is_a?(Array) && first['args'].length == 1
        return {valid: false, register: nil, error: 'source-bound ENTER entry shape is not validated'}
      end
      spec = first['args'][0]
      return {valid: false, register: nil, error: 'source-bound ENTER argument specification is malformed'} unless
        spec.is_a?(Integer) && spec.between?(0, 0x00ff_ffff)

      decoded = ClosureValues::PositionalEntry.decode(spec)
      return {valid: false, register: nil, error: 'source-bound ENTER block flags conflict'} if
        decoded[:block] == 1 && decoded[:no_block] == 1
      return {valid: true, register: nil} if decoded[:block] == 0

      keywords = (spec & 126) != 0 ? 1 : 0
      slot = 1 + decoded[:required] + decoded[:optional] + decoded[:rest] + decoded[:post] + keywords
      return {valid: false, register: slot, error: 'source-bound ENTER block register is outside the local frame'} unless
        slot.positive? && slot < record.fetch('nlocals') && slot < record.fetch('nregs')
      {valid: true, register: slot}
    rescue StandardError
      {valid: false, register: nil, error: 'source-bound ENTER shape validation failed closed'}
    end

    # Only a separately computed, current-IREP constant proof can exempt the
    # exact GETCONST/GETMCNST instruction from the default all-register
    # callback kill. Every record and site is rechecked against this snapshot.
    def validate_noncallback_constant_sites(record, entries)
      return {error: 'noncallback constant-site ledger is malformed'} unless entries.is_a?(Array)
      sites = Set.new
      seen = Set.new
      instructions = record.fetch('instructions')
      entries.each do |entry|
        return {error: 'noncallback constant-site entry is malformed'} unless entry.is_a?(Hash)
        site = entry['site']
        return {error: 'noncallback constant-site location is malformed'} unless site.is_a?(Hash)
        irep_id = site['irep']
        pc = site['pc']
        op = site['op']
        key = [irep_id, pc, op]
        return {error: 'noncallback constant-site does not match this IREP'} unless
          irep_id == record['id'] && pc.is_a?(Integer) && %w[GETCONST GETMCNST].include?(op)
        return {error: 'duplicate noncallback constant-site ledger entry'} unless seen.add?(key)
        names = entry['resolved_classrefs']
        return {error: 'noncallback constant-site has malformed resolved ClassRef names'} unless
          names.is_a?(Array) && !names.empty? && names.all? do |name|
            name.is_a?(String) && !name.empty? && name.valid_encoding?
          end && names.uniq.length == names.length
        return {error: 'noncallback constant-site lacks stable-world callback exclusions'} unless
          entry['constant_world_stable'] == true && entry['normal_lookup_callback_excluded'] == true
        matching = instructions.select { |instruction| instruction.is_a?(Hash) && instruction['pc'] == pc }
        return {error: 'noncallback constant-site does not identify one current constant instruction'} unless
          matching.length == 1 && matching.first['op'] == op
        sites << key.freeze
      end
      {sites: sites.freeze}
    rescue StandardError
      {error: 'noncallback constant-site validation failed closed'}
    end

    def child_setupvar_census(root)
      writes = Set.new
      done = Set.new
      queue = root.fetch('children').map { |child_id| [child_id, [root['id']]] }

      until queue.empty?
        child_id, path = queue.shift
        return {valid: false, reason: 'child IREP reference is missing'} unless @records.key?(child_id)
        return {valid: false, reason: 'child IREP lexical graph contains a cycle'} if path.include?(child_id)
        key = [child_id, path.freeze]
        next if done.include?(key)
        child = @records.fetch(child_id)
        shape = validate_frame(child)
        return {valid: false, reason: shape[:reason]} unless shape[:valid]
        operand_error = validate_static_child_operands(child)
        return {valid: false, reason: "child IREP static structure is malformed: #{operand_error}"} if operand_error

        child.fetch('instructions').each do |instruction|
          next unless instruction['op'] == 'SETUPVAR'
          source, slot, level = instruction.fetch('args')
          return {valid: false, reason: 'child SETUPVAR census has malformed capture coordinates'} unless
            valid_register?(source, child['nregs']) && slot.positive? && level >= 0
          ancestor_index = path.length - 1 - level
          if ancestor_index >= 0
            owner = @records.fetch(path.fetch(ancestor_index))
            return {valid: false, reason: 'child SETUPVAR target is outside its ancestor frame'} unless
              slot < owner.fetch('nlocals')
            writes << slot if owner['id'] == root['id']
          end
        end
        done << key
        next_path = path + [child_id]
        child.fetch('children').each { |grandchild| queue << [grandchild, next_path] }
      end

      {valid: true, registers: writes.freeze}
    rescue StandardError
      {valid: false, reason: 'complete-child SETUPVAR census failed closed'}
    end

    def transfer(record, instruction, state, source_bound_entry, entry, constant_exemptions,
                 captured_writes = nil, preserve_callback_locals = false)
      op = instruction.fetch('op')
      args = instruction.fetch('args')
      output = state.dup

      constant_site = [record.fetch('id'), instruction.fetch('pc'), op]
      if CALLBACK_BARRIER_OPS.include?(op) && !constant_exemptions.include?(constant_site)
        output = NativeCallFrameEffects.project(state: state, record: record,
          instruction: instruction, captured_writes: captured_writes,
          runtime_bound: source_bound_entry == true && preserve_callback_locals == true)
      end

      case op
      when 'MOVE'
        output[args[0]] = state[args[1]]
      when 'LOADNIL'
        output[args[0]] = Set[NIL_KIND].freeze
      when 'BLOCK', 'LAMBDA'
        output[args[0]] = Set[VM_CLOSURE_KIND].freeze
      when 'RESCUE'
        output[args[1]] = nil
      when 'ENTER'
        output.map! { nil }
        if source_bound_entry && entry[:valid] && entry[:register] &&
            record.fetch('instructions').first.equal?(instruction)
          output[entry[:register]] = Set.new(entry[:kinds] || SAFE_BLOCK_KINDS).freeze
        end
      when 'JMPUW'
        # Handler-free normal target is reviewed; carry no facts over unwind.
        output.map! { nil }
      when 'ARGARY', 'APOST'
        output.map! { nil }
      when 'CALL'
        output[0] = nil
      else
        if DEST_A_OPS.include?(op)
          output[args.fetch(0)] = nil
        elsif !NO_DEST_OPS.include?(op)
          output.map! { nil }
        end
      end
      output
    end

    def block_branch_successors(record, index, state, by_pc, all_edges)
      instruction = record.fetch('instructions').fetch(index)
      op = instruction.fetch('op')
      return all_edges unless %w[JMPIF JMPNOT JMPNIL].include?(op)
      kinds = state[instruction.fetch('args')[0]]
      if kinds.is_a?(BooleanTruth)
        take=op=='JMPIF' ? kinds.value : op=='JMPNOT' ? !kinds.value : false
        target=take ? by_pc.fetch(@cfg.send(:branch_target_pc,record,index,instruction.fetch('args')[1])) : index+1
        return all_edges.include?(target) ? [target] : []
      end
      return all_edges unless kinds.is_a?(Set) && !kinds.empty?
      known_nil = kinds == Set[NIL_KIND]
      known_non_nil = (kinds - Set[VM_CLOSURE_KIND, VM_NATIVE_PROC_KIND]).empty?
      return all_edges unless known_nil || known_non_nil
      take = op == 'JMPIF' ? known_non_nil : known_nil
      target = if take
        pc = @cfg.send(:branch_target_pc, record, index, instruction.fetch('args')[1])
        by_pc.fetch(pc)
      else
        index + 1
      end
      all_edges.include?(target) ? [target] : []
    end

    def join_states(left, right)
      return Array.new(left.length) unless left.length == right.length
      left.each_index.map do |index|
        first = left[index]
        second = right[index]
        if first.is_a?(BooleanTruth) && second.is_a?(BooleanTruth) && first==second
          first
        elsif first.is_a?(Set) && second.is_a?(Set)
          first | second
        else
          nil
        end
      end
    end

    def states_equal?(left, right)
      return false unless left && left.length == right.length
      left.each_index.all? { |index| left[index] == right[index] }
    end

    def valid_register?(register, nregs)
      register.is_a?(Integer) && nregs.is_a?(Integer) && register >= 0 && register < nregs
    end

    def unsupported(irep_id, instruction, operand_register, reason,
                    source_bound_entry: false, entry_shape_validated: false,
                    entry_block_register: nil, site_scope: nil)
      pc = instruction.is_a?(Hash) ? instruction['pc'] : nil
      Result.new(supported: false, irep_id: irep_id, pc: pc,
        operand_register: operand_register, possible_kinds: nil,
        reason: reason.to_s.freeze, source_bound_entry: source_bound_entry == true,
        entry_shape_validated: entry_shape_validated == true,
        entry_block_register: entry_block_register, site_scope: site_scope).freeze
    end
  end
end
