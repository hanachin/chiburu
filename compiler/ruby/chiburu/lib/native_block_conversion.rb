# frozen_string_literal: true
require_relative 'native_call_frame_effects'
require_relative 'block_argument_flow'
module ChiburuPrototype
  module NativeBlockConversion
    DECLARATION_SHA256 = '3bef089f989841e79de5a40e910a8aa93393fcd8832be6d6f89254040485570a'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('native_block_conversion')
    def reviewed? = Digest::SHA256.hexdigest(JSON.generate(declaration)) == DECLARATION_SHA256
    def assess(audit:, compiler_context:, snapshot:)
      base = NativeCallFrameEffects.assess(audit:audit,compiler_context:compiler_context,snapshot:snapshot)
      rows = audit.report.fetch('native_edges').select do |row|
        row['selector_role'] == 'ruby_dispatch' && Array(row['selector_superset_names']).include?('to_proc')
      end
      exact = rows.length == 1 && rows.first.values_at('owner','callee') == ['$vm_send','$vm_send'] &&
        rows.first['selector_superset_names'] == ['to_proc']
      block_opcodes = snapshot.fetch('ireps').all? do |record|
        record.fetch('instructions').none? { |i| %w[FIXEDCALLB FIXEDSELFB].include?(i['op']) }
      end
      # Source review of the 115 native vm_send block operands found nil,
      # forwarded $block, vm_native_send's freshly allocated NativeProc $tuple,
      # and vm_coroutine_next's freshly allocated NativeProc $callback.
      # The runtime identity gate binds those constructors and continuation
      # stores; no annotation about arbitrary guest inputs is accepted here.
      {'enabled'=>base['enabled'] == true && reviewed? && exact && block_opcodes,
        'checks'=>base.fetch('checks',{}).merge('reviewed_conversion_declaration'=>reviewed?,
          'unique_native_conversion_site'=>exact, 'only_reviewed_block_opcodes'=>block_opcodes), 'declaration'=>declaration}
    rescue StandardError
      {'enabled'=>false}
    end

    # A fresh literal immediately before the call is valid even in a rescue
    # region, provided no normal or exceptional entry can bypass its producer.
    # No facts are propagated through a handler, callback, or heap read.
    def adjacent_literal(snapshot:, record:, instruction:)
      flow=BlockArgumentFlow.new(snapshot)
      cfg=CallableBodyClosure.new(snapshot)
      return unless cfg.send(:validate_record,record).nil?
      return unless flow.send(:validate_frame,record)[:valid] &&
        flow.send(:validate_operand_tables,record,reject_unmodeled_control_flow:false).nil?
      rows=record.fetch('instructions'); index=rows.index(instruction)
      return unless index && index > 0 && %w[SENDB SSENDB].include?(instruction['op']) &&
        !instruction.key?('core_fixed') && !instruction.key?('core_operation')
      operand=flow.send(:explicit_block_operand_register,instruction)
      previous=rows[index-1]
      return unless previous['args'][0] == operand && %w[BLOCK LAMBDA LOADNIL LOADSYM].include?(previous['op'])
      return if record.fetch('catch_handlers').any? { |h| h['target'] == instruction['pc'] }
      rows.each_with_index do |row,i|
        next unless CallableBodyClosure::BRANCHES.include?(row['op'])
        offset=%w[JMP JMPUW].include?(row['op']) ? 0 : 1
        return if cfg.send(:branch_target_pc,record,i,row['args'][offset]) == instruction['pc']
      end
      if previous['op'] == 'LOADSYM'
        name=record.fetch('symbols')[previous['args'][1]]
        return unless name.is_a?(String) && !name.empty?
        {'kind'=>'finite_symbol','selectors'=>[name]}
      else
        {'kind'=>'nil_or_proc','selectors'=>[]}
      end
    rescue StandardError
      nil
    end
    # A fact at this site needs only paths that can reach this site. Reject
    # every handler entry that can flow here, and reject JMPUW because its
    # saved unwind continuation is not an ordinary CFG edge. No claim about
    # the value after an exception, or about whole-body reachability, is made.
    def handler_disjoint_block(snapshot:, record:, instruction:, entry_presence:,
                               noncallback_constant_sites:, runtime_bound:)
      return unless runtime_bound == true
      return unless snapshot.fetch('ireps').any? { |r| r.equal?(record) }
      handlers=record['catch_handlers']
      return unless handlers.is_a?(Array) && !handlers.empty?
      cfg=CallableBodyClosure.new(snapshot)
      return unless cfg.send(:validate_record,record).nil?
      rows=record.fetch('instructions')
      return if rows.any? { |row| row['op']=='JMPUW' }
      target=rows.index(instruction)
      return unless target && %w[SENDB SSENDB].include?(instruction['op'])
      by_pc=rows.each_with_index.to_h { |row,i| [row.fetch('pc'),i] }
      by_pc[record.fetch('ilen')]=rows.length
      successors=rows.each_index.to_h do |i|
        edges=cfg.send(:successors,record,i,by_pc)
        return if edges[:error]
        [i,edges.fetch(:indices)]
      end
      pending=handlers.map { |h| by_pc.fetch(h.fetch('target')) }
      seen=Set.new
      until pending.empty?
        i=pending.pop
        return if i==target
        next unless seen.add?(i)
        pending.concat(successors.fetch(i,[]))
      end
      normal=record.merge('catch_handlers'=>[])
      normal_snapshot=snapshot.merge('ireps'=>snapshot.fetch('ireps').map { |r| r.equal?(record) ? normal : r })
      flow=BlockArgumentFlow.new(normal_snapshot)
      operand=flow.send(:explicit_block_operand_register,instruction)
      proof=flow.prove(record:normal,instruction:instruction,operand_register:operand,
        source_bound_entry:true,entry_block_presence:entry_presence,
        noncallback_constant_sites:noncallback_constant_sites,preserve_callback_locals:true)
      return unless proof.supported?
      {'kind'=>'nil_or_proc','selectors'=>[],
        'proof_scope'=>'normal entry paths to this site; all handler entries are disjoint',
        'handler_targets'=>handlers.map { |h| h.fetch('target') },
        'whole_irep_complete'=>false}
    rescue StandardError
      nil
    end
  end
end
