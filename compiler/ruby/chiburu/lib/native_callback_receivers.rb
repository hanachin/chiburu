# frozen_string_literal: true
require_relative 'receiver_dispatch_context'
require_relative 'entry_receiver_seed'
require_relative 'native_block_conversion'

module ChiburuPrototype
  # Per-edge receiver projection. Unknown edges never borrow the type of a
  # neighbouring edge which happens to use the same selector.
  module NativeCallbackReceivers
    BLOCK_OWNERS = %w[$vm_array_new $vm_array_fill $vm_hash_iteration
      $vm_catch $vm_collection_enum_advance $vm_native_array_iterate
      $vm_native_string_iterate].freeze
    module_function

    def assess(audit:, compiler_context:, snapshot:, block_gate:)
      current = audit.instance_of?(NativeRuntimeEdgeAudit::Result) &&
        audit.entry_contract == 'host_call_json_env' && audit.coverage_complete? &&
        audit.validate_for_compiler_context(generator: compiler_context,
          snapshot: snapshot, emitted_wat: audit.emitted_wat)
      source = current && NativeConstantMutationEffects.runtime_source_identity['supported'] == true &&
        CallableScopeSemanticPins.verify(generator: compiler_context)['supported'] == true
      rows = current ? receiver_rows(wat:audit.emitted_wat, symbol_ids:audit.emitted_symbol_ids,
        rows:audit.report.fetch('native_edges')) : []
      project(rows: rows, snapshot: snapshot, runtime_bound: source == true,
        blocks_normalized: block_gate['enabled'] == true,
        root_value: current ? compiler_context.send(:root) : nil).merge(
          'core_push_rows'=>rows.select { |r|Array(r['selector_superset_names']).include?('<<') })
    rescue StandardError, SystemStackError => error
      {'enabled'=>false, 'reason'=>error.class.name, 'sites'=>[]}
    end

    # Read only the exact WAT already bound by the genuine immutable Result.
    # Keep this consumer projection outside the pinned audit implementation.
    def receiver_rows(wat:, symbol_ids:, rows:)
      parser=NativeRuntimeEdgeAudit::Analyzer.new(wat,symbol_ids)
      code=parser.instance_variable_get(:@code)
      rows.map do |row|
        next row unless (Array(row['selector_superset_names']) & %w[call <<]).any?
        offset=row['offset'];receiver=nil
        if offset.is_a?(Integer) && offset>=0 && offset<code.bytesize &&
            parser.send(:owner_at,offset)&.name==row['owner']
          node=parser.send(:expression_at,offset)
          value=node.children[2]
          if %w[call return_call].include?(node.children[0]) && node.children[1]==row['callee'] &&
              value.is_a?(NativeRuntimeEdgeAudit::Analyzer::Node)
            receiver=code.byteslice(value.start,value.finish-value.start).strip.force_encoding(Encoding::UTF_8)
          end
        end
        row.merge('receiver_expression'=>receiver)
      end
    rescue StandardError, SystemStackError
      # No extracted receiver is a valid precision fallback. Never carry a
      # caller-supplied annotation through an extraction failure.
      rows.map { |row|row.reject { |key,_|key=='receiver_expression' } }
    end

    def project(rows:, snapshot:, runtime_bound:, blocks_normalized:, root_value: nil)
      return {'enabled'=>false, 'sites'=>[]} unless runtime_bound == true && rows.is_a?(Array)
      context = ReceiverDispatchContext.new(snapshot)
      root_bound = EntryReceiverSeed.for_saved_root(snapshot,runtime_bound:runtime_bound)
      proc_bound = context.for_mapping('Proc#call')
      sites = rows.filter_map do |row|
        next unless Array(row['selector_superset_names']).include?('call')
        bound = nil
        role = 'unknown_callable'
        receiver = row['receiver_expression']
        eligible = row['callee'] == '$vm_send' && row['selector_role'] == 'ruby_dispatch' &&
          row['selector_superset_names'] == ['call']
        if eligible && blocks_normalized && BLOCK_OWNERS.include?(row['owner']) && receiver == '(local.get $block)'
          bound = proc_bound
          role = 'normalized_block'
        elsif eligible && row['owner'] == '$vm_hash_default' &&
            receiver == '(i64.load offset=56 (i32.wrap_i64 (local.get $self)))'
          bound = proc_bound
          role = 'validated_hash_default_proc'
        elsif eligible && row['owner'] == '$hce_raw_app_call' && root_value.is_a?(Integer) && root_value.positive? && receiver == "(i64.const #{root_value})"
          # Use the actual source-bound generator root offset, never the
          # snapshot object id or a presumed fixed heap address.
          bound = root_bound
          role = 'host_root_app'
        end
        {'site_id'=>row['site_id'], 'owner'=>row['owner'], 'offset'=>row['offset'],
          'receiver_expression'=>receiver, 'selector'=>'call', 'role'=>role,
          'receiver_context'=>bound, 'applied'=>!bound.nil?}
      end
      {'enabled'=>true, 'sites'=>sites,
        'unknown_site_count'=>sites.count { |s| !s['applied'] },
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end
    # A reread of this activation's normalized block immediately before
    # BLKCALL is valid even inside a handler region. Nil raises before lookup
    # in the pinned fixed-arity BLKCALL emitter; only Proc kinds reach #call.
    def adjacent_current_block(snapshot:, record:, instruction:, runtime_bound:)
      return false unless runtime_bound == true && instruction['op']=='BLKCALL'
      return false unless snapshot.fetch('ireps').any? { |r|r.equal?(record) }
      cfg=CallableBodyClosure.new(snapshot)
      flow=BlockArgumentFlow.new(snapshot)
      return false unless cfg.send(:validate_record,record).nil? &&
        flow.send(:validate_frame,record)[:valid] &&
        flow.send(:valid_instruction_operands?,record,instruction)
      rows=record.fetch('instructions');index=rows.index(instruction)
      return false unless index && index.positive?
      previous=rows[index-1];a,argc=instruction['args']
      return false unless argc.is_a?(Integer) && argc.between?(0,14) &&
        previous['op']=='BLKPUSH' && previous['args'][0]==a &&
        previous['args'][1].is_a?(Integer) && (previous['args'][1] & 15)==0 &&
        flow.send(:valid_instruction_operands?,record,previous) &&
        !previous.key?('core_operation') && !previous.key?('core_fixed')
      return false if record.fetch('catch_handlers').any? { |h|h['target']==instruction['pc'] }
      rows.each_with_index do |row,i|
        next unless CallableBodyClosure::BRANCHES.include?(row['op'])
        operand=%w[JMP JMPUW].include?(row['op']) ? 0 : 1
        return false if cfg.send(:branch_target_pc,record,i,row['args'][operand])==instruction['pc']
      end
      true
    rescue StandardError, SystemStackError
      false
    end
    # The emitted core Array#<< arm rejects non-Array receivers before the
    # dispatch. Check the actual dominating guard and both no-callback normal
    # writes, rather than inferring a receiver from the selector's spelling.
    def core_array_push_bound(rows:, wat:, snapshot:, runtime_bound:)
      return nil unless runtime_bound == true && rows.is_a?(Array) && wat.is_a?(String)
      matches=rows.select { |r|Array(r['selector_superset_names']).include?('<<') }
      return nil if matches.empty?
      prefix=/\(if \(i32.eq \(local.get \$op\) \(i32.const \d+\)\) \(then \(if \(i32.ne \(call \$vm_kind \(local.get \$self\)\) \(i32.const 2\)\) \(then \(return \(i32.const 1\) \(call \$vm_error \(i32.const \d+\)\) \(i64.const 0\)\)\)\) \(if \(i32.ne \(local.get \$argc\) \(i32.const 1\)\) \(then \(return \(i32.const 1\) \(call \$vm_error \(i32.const \d+\)\) \(i64.const 0\)\)\)\) \(global.set \$vm_object_native_only \(i32.const 1\)\) \(global.set \$vm_object_allow_private \(i32.const 1\)\) \(return \z/
      return nil unless matches.all? do |row|
        offset=row['offset']
        row.values_at('owner','callee','receiver_expression')==['$core_internal_send','$vm_send','(local.get $self)'] &&
          row['selector_role']=='ruby_dispatch' && row['selector_superset_names']==['<<'] &&
          offset.is_a?(Integer) && offset.positive? && offset<=wat.bytesize &&
          prefix.match?(wat.byteslice([offset-2000,0].max,[offset,2000].min))
      end
      ReceiverDispatchContext.new(snapshot).for_mapping('Array#<<')
    rescue StandardError
      nil
    end
  end
end
