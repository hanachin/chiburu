# frozen_string_literal: true
require_relative 'native_runtime_edge_audit_ir'
require_relative '../chiburu/lib/native_callback_receivers'
require_relative '../chiburu/lib/native_copy_activation_contracts'

module ChiburuPrototype
  # Consumer projections share the audit's authenticated structural index.
  # The legacy projections and all source/context gates retain their authority;
  # this adapter replaces only their WAT readers with semantic tree reads.
  module NativeRuntimeEdgeConsumersIR
    module_function

    def tree(node)
      return node unless node.is_a?(NativeRuntimeEdgeAudit::Analyzer::Node)
      node.children.map { |child| tree(child) }
    end

    def receiver_rows(index:, rows:)
      rows.map do |row|
        next row unless (Array(row['selector_superset_names']) & %w[call <<]).any?
        site = index.call_at(row['offset'])
        receiver = nil
        if site && site[:owner] == row['owner'] && site[:callee] == row['callee']
          value = site.fetch(:node).children[2]
          receiver = index.text(value).strip if value.is_a?(NativeRuntimeEdgeAudit::Analyzer::Node)
        end
        row.merge('receiver_expression'=>receiver)
      end
    rescue StandardError, SystemStackError
      rows.map { |row| row.reject { |key, _| key == 'receiver_expression' } }
    end

    def helper_callers(index)
      index.calls.filter_map do |site|
        next unless site[:callee] == '$vm_object_copy'
        {'owner'=>site[:owner], 'expression'=>index.text(site.fetch(:node)).gsub(/\s+/, ' ')}
      end
    end

    def helper_references(index)
      references = 0
      index.assembly.definitions.each do |definition|
        case definition
        when ModuleIR::Function
          references += 1 if definition.id == 'vm_object_copy'
          definition.each_instruction do |instruction|
            references += instruction.arguments.count do |argument|
              argument.is_a?(ModuleIR::Ref) && argument.kind == :function && argument.id == 'vm_object_copy'
            end
          end
        when ModuleIR::Table
          references += definition.elements.count { |ref| ref.id == 'vm_object_copy' }
        end
      end
      # The old closed-inventory check also rejected identifier collisions.
      # Preserve that conservative boundary for native local/label/global
      # names instead of mistaking them for an allowed function reference.
      index.assembly.fields.each do |field|
        definition = field.definition
        references += 1 if !definition.is_a?(ModuleIR::Function) && definition.id == 'vm_object_copy'
        if field.style == :native && definition.is_a?(ModuleIR::Function)
          value = field.value
          references += (value.fetch('params') + value.fetch('locals')).count { |name, _| name == 'vm_object_copy' }
          pending = value.fetch('body').dup
          until pending.empty?
            node = pending.pop
            unless %w[call return_call].include?(node.fetch('op'))
              references += node.fetch('arguments', []).count { |argument| argument == 'vm_object_copy' }
            end
            pending.concat(node.fetch('children', []))
            node.fetch('bodies', []).each { |body| pending.concat(body) }
          end
        elsif definition.is_a?(ModuleIR::Function)
          definition.each_instruction do |instruction|
            references += instruction.arguments.count do |argument|
              argument.is_a?(ModuleIR::Ref) && argument.kind != :function && argument.id == 'vm_object_copy'
            end
          end
        end
      end
      references
    end

    def unsigned_decimal?(value)
      value.is_a?(String) && Integer(value, 10).to_s == value && Integer(value, 10) >= 0
    rescue ArgumentError
      false
    end

    def error_guard?(node, condition)
      shape = tree(node)
      return false unless shape.is_a?(Array) && shape.length == 3 && shape[0] == 'if' && shape[1] == condition
      branch = shape[2]
      return false unless branch.is_a?(Array) && branch.length == 2 && branch[0] == 'then'
      result = branch[1]
      return false unless result.is_a?(Array) && result.length == 4 && result[0] == 'return' &&
        result[1] == ['i32.const', '1'] && result[3] == ['i64.const', '0']
      error = result[2]
      error.is_a?(Array) && error.length == 3 && error[0, 2] == ['call', '$vm_error'] &&
        error[2].is_a?(Array) && error[2].length == 2 && error[2][0] == 'i32.const' && unsigned_decimal?(error[2][1])
    end

    # Require the actual enclosing branch and the two dominating guard returns.
    # A nearby similarly spelled selector or detached guard grants no bound.
    def core_array_push_site?(index, row)
      return false unless row.values_at('owner', 'callee', 'receiver_expression') ==
        ['$core_internal_send', '$vm_send', '(local.get $self)'] &&
        row['selector_role'] == 'ruby_dispatch' && row['selector_superset_names'] == ['<<']
      site = index.call_at(row['offset'])
      return false unless site && site[:owner] == row['owner'] && site[:callee] == row['callee']
      call = site.fetch(:node)
      return false unless tree(call.children[2]) == ['local.get', '$self']
      path = node_path(index.function_ast(row['owner']), call)
      return false unless path && path.length >= 4
      enclosing, branch, result = path[-4, 3]
      return false unless result.children[0] == 'return' && result.children[1].equal?(call) &&
        branch.children[0] == 'then' && enclosing.children[0] == 'if' &&
        enclosing.children.length >= 3 && enclosing.children[2].equal?(branch)
      condition = tree(enclosing.children[1])
      return false unless condition.is_a?(Array) && condition.length == 3 &&
        condition[0, 2] == ['i32.eq', ['local.get', '$op']] && condition[2].is_a?(Array) &&
        condition[2].length == 2 && condition[2][0] == 'i32.const' && unsigned_decimal?(condition[2][1])
      prefix = branch.children[1, 5]
      return false unless prefix && prefix.length == 5 && prefix.last.equal?(result)
      kind = ['i32.ne', ['call', '$vm_kind', ['local.get', '$self']], ['i32.const', '2']]
      argc = ['i32.ne', ['local.get', '$argc'], ['i32.const', '1']]
      error_guard?(prefix[0], kind) && error_guard?(prefix[1], argc) &&
        tree(prefix[2]) == ['global.set', '$vm_object_native_only', ['i32.const', '1']] &&
        tree(prefix[3]) == ['global.set', '$vm_object_allow_private', ['i32.const', '1']]
    rescue StandardError, SystemStackError
      false
    end

    def node_path(root, target, path = [])
      return nil unless root.is_a?(NativeRuntimeEdgeAudit::Analyzer::Node)
      current = path + [root]
      return current if root.equal?(target)
      root.children.each do |child|
        found = node_path(child, target, current)
        return found if found
      end
      nil
    end

    module CallbackProjection
      def receiver_rows(wat:, symbol_ids:, rows:)
        index = NativeRuntimeEdgeAuditIR.index_for(wat)
        return super unless index
        NativeRuntimeEdgeConsumersIR.receiver_rows(index:index, rows:rows)
      rescue StandardError, SystemStackError
        rows.map { |row| row.reject { |key, _| key == 'receiver_expression' } }
      end

      def core_array_push_bound(rows:, wat:, snapshot:, runtime_bound:)
        index = NativeRuntimeEdgeAuditIR.index_for(wat)
        return super unless index
        return nil unless runtime_bound == true && rows.is_a?(Array)
        matches = rows.select { |row| Array(row['selector_superset_names']).include?('<<') }
        return nil if matches.empty? || !matches.all? { |row| NativeRuntimeEdgeConsumersIR.core_array_push_site?(index, row) }
        ReceiverDispatchContext.new(snapshot).for_mapping('Array#<<')
      rescue StandardError, SystemStackError
        nil
      end
    end

    module CopyProjection
      def project(audit:, generator:, snapshot:, lifecycle_inventory:)
        # Only a genuine Result can select the structural path. The remaining
        # prerequisites intentionally match the existing contract exactly.
        return super unless audit.instance_of?(NativeRuntimeEdgeAudit::Result)
        index = NativeRuntimeEdgeAuditIR.index_for(audit.emitted_wat)
        return super unless index
        denied = {'enabled'=>false, 'selection_authorized'=>false, 'retention_authorized'=>false}
        return denied.merge('reason'=>'copy DSL mismatch') unless
          JSON.parse(File.read(File.expand_path('../chiburu/lib/native_copy_activation_contracts.json', __dir__))) == declaration
        return denied.merge('reason'=>'current constructor source inventory is required') unless
          lifecycle_inventory.is_a?(Hash) && lifecycle_inventory['compiler_context_validated'] == true &&
          lifecycle_inventory['source_pins_complete'] == true && lifecycle_inventory['emitter_source_boundary_complete'] == true &&
          lifecycle_inventory['native_edge_inventory_complete'] == true
        return denied.merge('reason'=>'current in-process Host audit and reviewed runtime are required') unless
          audit.entry_contract == 'host_call_json_env' && audit.coverage_complete? &&
          audit.validate_for_compiler_context(generator:generator, snapshot:snapshot, emitted_wat:audit.emitted_wat) &&
          NativeConstantMutationEffects.runtime_source_identity['supported'] == true
        inventory = lookup_inventory(audit.report, audit.emitted_symbol_ids)
        return denied.merge('reason'=>'copy lookup inventory mismatch', 'lookup_inventory'=>inventory) unless inventory['complete']
        callers = NativeRuntimeEdgeConsumersIR.helper_callers(index)
        references = NativeRuntimeEdgeConsumersIR.helper_references(index)
        return denied.merge('reason'=>'copy helper producer inventory mismatch', 'callers'=>callers) unless
          callers_valid?(callers) && references == callers.length + 1
        {'enabled'=>true, 'helper_symbol_references'=>references, 'lookup_inventory'=>inventory, 'callers'=>callers,
          'source_scope'=>'current native lifecycle pins and complete 65-file runtime identity',
          'deferred_selectors'=>self::DEFERRED, 'producers'=>self::PRODUCERS,
          'selection_authorized'=>false, 'retention_authorized'=>false}
      rescue StandardError, SystemStackError => error
        {'enabled'=>false, 'reason'=>"copy lifecycle failed closed: #{error.class}",
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
    end
  end
  NativeCallbackReceivers.singleton_class.prepend(NativeRuntimeEdgeConsumersIR::CallbackProjection)
  NativeCopyActivationContracts.singleton_class.prepend(NativeRuntimeEdgeConsumersIR::CopyProjection)
  [NativeRuntimeEdgeConsumersIR, NativeRuntimeEdgeConsumersIR::CallbackProjection,
    NativeRuntimeEdgeConsumersIR::CopyProjection].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter, path:__FILE__)
  end
end
