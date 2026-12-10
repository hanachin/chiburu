# frozen_string_literal: true

require 'set'
require_relative 'runtime_source_loader_boundary'

module ChiburuPrototype
  # Diagnostic-only structural check for WebAssembly function entry paths to
  # the private HostCodec raw app body. This is deliberately not source-bound
  # authority and says nothing about host callback effects or deletion.
  module HostRawExportReachabilityV122
    VERSION = 'host-raw-export-reachability-v122'.freeze
    RAW_FUNCTION = '$hce_raw_app_call'.freeze
    ENTRY_EXPORT = 'app_call'.freeze
    INDIRECT_OPS = %w[call_indirect return_call_indirect].freeze
    REFERENCE_CALL_OPS = %w[call_ref return_call_ref].freeze
    CALL_OPS = (%w[call return_call] + INDIRECT_OPS + REFERENCE_CALL_OPS).freeze
    TABLE_MUTATION_OPS = %w[
      table.set table.grow table.fill table.copy table.init elem.drop
      table.get ref.func
    ].freeze

    module_function

    def diagnose(wat:)
      failures = []
      unless wat.is_a?(String)
        return report(failures: ['WAT must be a String'])
      end

      parsed = RuntimeSourceLoaderBoundary.module_children(wat)
      failures.concat(Array(parsed['failures']))
      return report(failures: failures) unless failures.empty?

      children = parsed.fetch('children')
      imports, definitions = collect_functions(children, failures)
      tables = collect_tables(children, failures)
      function_rows = imports + definitions
      assign_function_indices!(function_rows)
      function_by_name = function_rows.filter_map do |row|
        [row['name'], row] if row['name']
      end.to_h
      failures << 'duplicate function identifiers prevent exact call binding' unless
        function_by_name.length == function_rows.filter_map { |row| row['name'] }.length
      function_by_index = function_rows.to_h { |row| [row.fetch('index'), row] }

      exports = collect_exports(children, function_rows, function_by_name,
        function_by_index, failures)
      reject_reference_globals(children, failures)
      start_targets = collect_starts(children, function_by_name, function_by_index, failures)
      failures << 'module start function bypasses the app_call entry gate' unless start_targets.empty?

      table_slots = collect_elements(children, tables, function_by_name,
        function_by_index, failures)
      exported_tables = exports.filter_map { |row| row['table'] && row }
      unless exported_tables.empty?
        failures << 'exported table is an additional externally callable entry surface'
      end

      raw_rows = function_rows.select { |row| row['name'] == RAW_FUNCTION }
      failures << 'private raw app body is missing or ambiguous' unless raw_rows.one? && raw_rows.first['defined']
      raw = raw_rows.one? ? raw_rows.first : nil

      adjacency = Hash.new { |hash, key| hash[key] = Set.new }
      function_rows.each do |row|
        next unless row['defined']
        ast = row.fetch('ast')
        reject_flat_call_or_table_ops(ast, row, failures)
        walk(ast) do |node|
          op = node[0]
          if REFERENCE_CALL_OPS.include?(op)
            failures << "#{op} reference-call provenance is outside this diagnostic scope"
          elsif TABLE_MUTATION_OPS.include?(op)
            failures << "#{op} can change or leak table function references"
          elsif %w[call return_call].include?(op)
            target = resolve_function_operand(node[1], function_by_name,
              function_by_index, failures, "#{op} in #{row['key']}")
            adjacency[row.fetch('key')] << target.fetch('key') if target
          elsif INDIRECT_OPS.include?(op)
            table = resolve_call_table(node, tables, failures, row)
            next unless table
            if table['imported']
              failures << "#{op} uses an imported table with externally controlled provenance"
              next
            end
            table_slots.fetch(table.fetch('index'), {}).each_value do |target|
              adjacency[row.fetch('key')] << target.fetch('key')
            end
          end
        end
      end

      entry_exports = exports.select { |row| row['name'] == ENTRY_EXPORT && row['function'] }
      failures << 'expected exactly one public app_call function export' unless entry_exports.one?
      failures << 'app_call export is not a defined function' if entry_exports.one? && !entry_exports.first['function']['defined']

      reachable_by_export = exports.filter_map do |export|
        function = export['function']
        next unless function
        path = path_to(function.fetch('key'), raw&.fetch('key'), adjacency)
        export.merge('raw_path' => path) if path
      end
      raw_reachable_names = reachable_by_export.map { |row| row.fetch('name') }.uniq.sort
      if entry_exports.one? && !reachable_by_export.any? { |row| row['name'] == ENTRY_EXPORT }
        failures << 'public app_call gate does not statically reach the private raw body'
      end
      start_raw_paths = start_targets.filter_map do |target|
        path = path_to(target.fetch('key'), raw&.fetch('key'), adjacency)
        {'target' => target['name'] || target['key'], 'raw_path' => path} if path
      end
      only_gate_reaches_raw = failures.empty? && raw_reachable_names == [ENTRY_EXPORT] &&
        entry_exports.one? && reachable_by_export.any? { |row| row['name'] == ENTRY_EXPORT }
      gate_property = if raw_reachable_names.any? { |name| name != ENTRY_EXPORT }
        'BYPASS_DETECTED'
      elsif !failures.empty?
        'NOT_PROVEN_INCOMPLETE'
      elsif only_gate_reaches_raw
        'EXCLUSIVE_GATE_OBSERVED_IN_STATIC_GRAPH'
      else
        'APP_CALL_GATE_NOT_CONNECTED_TO_RAW'
      end

      report(failures: failures.uniq,
        extra: {
          'raw_function' => RAW_FUNCTION,
          'entry_export' => ENTRY_EXPORT,
          'entry_export_count' => entry_exports.length,
          'exported_function_count' => exports.count { |row| row['function'] },
          'raw_reachable_exports' => reachable_by_export.sort_by { |row| row.fetch('name') }.map do |row|
            function = row.fetch('function')
            {'name'=>row.fetch('name'),
              'function'=>function.slice('name', 'key', 'index', 'defined'),
              'raw_path'=>row.fetch('raw_path')}
          end,
          'raw_reachable_export_names' => raw_reachable_names,
          'start_targets' => start_targets.map { |row| row['name'] || row['key'] },
          'start_raw_paths' => start_raw_paths,
          'table_count' => tables.length,
          'indirect_call_count' => function_rows.sum { |row| row.fetch('indirect_call_count', 0) },
          'table_slots_with_functions' => table_slots.transform_values do |slots|
            slots.sort.to_h.transform_values { |row| row['name'] || row['key'] }
          end,
          'only_app_call_gate_reaches_raw' => only_gate_reaches_raw,
          'raw_entry_gate_property' => gate_property,
          'proof_scope' => 'diagnostic static export-to-raw reachability over direct calls and statically initialized internal tables; no source-bound authority, host callback effect, memory effect, or deletion claim'
        })
    rescue StandardError => error
      report(failures: ["diagnostic refused: #{error.class}"])
    end

    def report(failures:, extra: {})
      {
        'version' => VERSION,
        'status' => failures.empty? ? 'GRAPH_COMPLETE' : 'GRAPH_INCOMPLETE_FAIL_CLOSED',
        'complete' => failures.empty?,
        'graph_complete' => failures.empty?,
        'raw_entry_gate_property' => extra.fetch('raw_entry_gate_property', 'NOT_PROVEN_INCOMPLETE'),
        'consumer_supported' => false,
        'selection_authorized' => false,
        'retention_authorized' => false,
        'deletion_authorized' => false,
        'failures' => failures,
        'raw_function' => RAW_FUNCTION,
        'entry_export' => ENTRY_EXPORT
      }.merge(extra)
    end
    private_class_method :report

    def collect_functions(children, failures)
      imports = []
      definitions = []
      imported_table_seen = false
      children.each do |child|
        if child['head'] == 'import'
          ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
          descriptors = ast.drop(3).select { |node| node.is_a?(Array) }
          descriptors.each do |descriptor|
            case descriptor[0]
            when 'func'
              name = descriptor[1].is_a?(String) && descriptor[1].start_with?('$') ? descriptor[1] : nil
              imports << {'name' => name, 'key' => name || "@import#{imports.length}",
                'defined' => false, 'ast' => nil, 'indirect_call_count' => 0}
            when 'table'
              imported_table_seen = true
            end
          end
        elsif child['head'] == 'func'
          ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
          name = child['name']
          inline_import = ast.drop(2).find { |node| node.is_a?(Array) && node[0] == 'import' }
          if inline_import
            failures << 'inline-imported function declarations are outside this diagnostic scope'
            imports << {'name' => name, 'key' => name || "@import#{imports.length}",
              'defined' => false, 'ast' => nil, 'indirect_call_count' => 0,
              'form_text' => child['text']}
          else
            definitions << {'name' => name, 'key' => name || "@func#{definitions.length}",
              'defined' => true, 'ast' => ast, 'indirect_call_count' => 0,
              'form_text' => child['text'], 'form_object_id' => child.object_id}
          end
        end
      end
      failures << 'imported tables require independently closed host/table provenance' if imported_table_seen
      [imports, definitions]
    end
    private_class_method :collect_functions

    def assign_function_indices!(rows)
      rows.each_with_index { |row, index| row['index'] = index }
    end
    private_class_method :assign_function_indices!

    def collect_tables(children, failures)
      imported_count = children.sum do |child|
        next 0 unless child['head'] == 'import'
        ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
        ast.drop(3).count { |node| node.is_a?(Array) && node[0] == 'table' }
      end
      tables = Array.new(imported_count) do |index|
        {'index' => index, 'name' => nil, 'imported' => true, 'minimum' => nil}
      end
      children.each do |child|
        next unless child['head'] == 'table'
        ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
        name, minimum, reference_type = parse_table_declaration(ast)
        inline_import = ast.drop(1).any? do |part|
          part.is_a?(Array) && part[0] == 'import'
        end
        inline_export = ast.drop(1).any? do |part|
          part.is_a?(Array) && part[0] == 'export'
        end
        failures << 'inline-imported table is outside this diagnostic scope' if inline_import
        failures << 'inline-exported table is an additional externally callable entry surface' if inline_export
        failures << 'shared table has externally concurrent provenance' if ast.include?('shared')
        unless minimum && reference_type == 'funcref'
          failures << 'table declaration is not a supported fixed-minimum funcref table'
        end
        tables << {'index' => tables.length, 'name' => name,
          'imported' => false, 'minimum' => minimum}
      end
      duplicate_names = tables.filter_map { |row| row['name'] }.tally.select { |_name, count| count > 1 }
      failures << 'duplicate table identifiers prevent exact call_indirect binding' unless duplicate_names.empty?
      tables
    end
    private_class_method :collect_tables

    def parse_table_declaration(ast)
      return [nil, nil, nil] unless ast.is_a?(Array) && ast[0] == 'table'
      parts = ast.drop(1)
      name = parts.first.is_a?(String) && parts.first.start_with?('$') ? parts.shift : nil
      numeric = parts.find { |part| part.is_a?(String) && part.match?(/\A\d+\z/) }
      reference_type = parts.find { |part| part == 'funcref' || part == 'externref' }
      [name, numeric && Integer(numeric, 10), reference_type]
    end
    private_class_method :parse_table_declaration

    def collect_exports(children, function_rows, function_by_name, function_by_index, failures)
      exports = []
      children.each do |child|
        if child['head'] == 'func'
          ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
          function = function_rows.find do |row|
            row['defined'] && row['form_object_id'] == child.object_id
          end
          next unless function
          start_index = ast[1].is_a?(String) && ast[1].start_with?('$') ? 2 : 1
          inline = ast.drop(start_index).select do |node|
            node.is_a?(Array) && node[0] == 'export' && node[1].is_a?(String)
          end
          inline.each do |node|
            exports << {'name' => unquote(node[1]), 'function' => function, 'table' => nil}
          end
        elsif child['head'] == 'export'
          ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
          name = ast[1].is_a?(String) ? unquote(ast[1]) : nil
          descriptor = ast[2]
          next unless descriptor.is_a?(Array)
          if descriptor[0] == 'func'
            function = resolve_function_operand(descriptor[1], function_by_name,
              function_by_index, failures, "export #{name.inspect}")
            exports << {'name' => name || '<unnamed-export>', 'function' => function, 'table' => nil}
          elsif descriptor[0] == 'table'
            exports << {'name' => name || '<unnamed-export>', 'function' => nil, 'table' => descriptor[1]}
          end
        elsif child['head'] == 'table'
          ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
          inline = ast.drop(1).select do |node|
            node.is_a?(Array) && node[0] == 'export' && node[1].is_a?(String)
          end
          inline.each do |node|
            exports << {'name' => unquote(node[1]), 'function' => nil,
              'table' => ast[1].is_a?(String) && ast[1].start_with?('$') ? ast[1] : '<inline-table>'}
          end
        end
      end
      exports
    end
    private_class_method :collect_exports

    def collect_starts(children, function_by_name, function_by_index, failures)
      children.filter_map do |child|
        next unless child['head'] == 'start'
        ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
        resolve_function_operand(ast[1], function_by_name, function_by_index,
          failures, 'module start')
      end
    end
    private_class_method :collect_starts

    def collect_elements(children, tables, function_by_name, function_by_index, failures)
      slots = Hash.new { |hash, key| hash[key] = {} }
      children.each do |child|
        next unless child['head'] == 'elem'
        ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
        parts = ast.drop(1)
        table_index = 0
        if parts.first.is_a?(Array) && parts.first[0] == 'table'
          table_index = resolve_table_index(parts.shift[1], tables, failures, 'element segment')
        end
        offset = parts.shift
        unless offset.is_a?(Array) && offset[0] == 'i32.const' && offset[1].to_s.match?(/\A\d+\z/)
          failures << 'passive, declarative, or dynamic element segment has unknown table provenance'
          next
        end
        base = Integer(offset[1], 10)
        expression_parts = parts.first == 'func' ? parts.drop(1) : parts
        expression_form = expression_parts.any? { |part| part.is_a?(Array) }
        parts.shift if parts.first == 'func'
        table = tables.find { |row| row['index'] == table_index }
        unless table && !table['imported'] && table['minimum'].is_a?(Integer) &&
            base + parts.length <= table['minimum']
          failures << 'element segment target table or bounds are not statically closed'
          next
        end
        parts.each_with_index do |operand, index|
          target = if expression_form && operand.is_a?(Array) && operand[0] == 'ref.func'
            resolve_function_operand(operand[1], function_by_name,
              function_by_index, failures, 'element segment ref.func')
          elsif expression_form && operand.is_a?(Array) && operand == ['ref.null', 'func']
            nil
          elsif !expression_form
            resolve_function_operand(operand, function_by_name,
              function_by_index, failures, 'element segment function')
          else
            failures << 'element segment contains an unsupported reference initializer'
            nil
          end
          slots[table_index][base + index] = target if target
        end
      end
      slots
    end
    private_class_method :collect_elements

    def reject_flat_call_or_table_ops(ast, function, failures)
      inspect_atoms = lambda do |node|
        next unless node.is_a?(Array)
        folded = CALL_OPS.include?(node[0]) || TABLE_MUTATION_OPS.include?(node[0])
        node.each_with_index do |child, index|
          if child.is_a?(Array)
            inspect_atoms.call(child)
          elsif child.is_a?(String) && (CALL_OPS.include?(child) || TABLE_MUTATION_OPS.include?(child))
            next if folded && index.zero?
            failures << "flat #{child} syntax in #{function['key']} is outside the folded-WAT diagnostic scope"
          end
        end
      end
      inspect_atoms.call(ast)
    end
    private_class_method :reject_flat_call_or_table_ops

    def resolve_function_operand(operand, by_name, by_index, failures, where)
      unless operand.is_a?(String)
        failures << "#{where} has a missing or malformed function operand"
        return nil
      end
      target = if operand.start_with?('$')
        by_name[operand]
      elsif operand.match?(/\A\d+\z/)
        by_index[Integer(operand, 10)]
      end
      failures << "#{where} targets an unknown function #{operand.inspect}" unless target
      target
    end
    private_class_method :resolve_function_operand

    def resolve_table_index(operand, tables, failures, where)
      table = if operand.is_a?(String) && operand.start_with?('$')
        tables.find { |row| row['name'] == operand }
      elsif operand.is_a?(String) && operand.match?(/\A\d+\z/)
        tables.find { |row| row['index'] == Integer(operand, 10) }
      end
      failures << "#{where} references an unknown table #{operand.inspect}" unless table
      table && table['index']
    end
    private_class_method :resolve_table_index

    def resolve_call_table(node, tables, failures, function)
      table_operands = node.drop(1).select do |child|
        child.is_a?(Array) && child[0] == 'table'
      end
      failures << 'indirect call has multiple table operands' if table_operands.length > 1
      unless table_operands.empty?
        failures << 'nested table annotation syntax is outside the v122 WABT-validated diagnostic scope'
        function['indirect_call_count'] += 1
        return nil
      end
      bare_operands = node.drop(1).select do |child|
        child.is_a?(String) && (child.start_with?('$') || child.match?(/\A\d+\z/))
      end
      direct_atoms = node.drop(1).select { |child| child.is_a?(String) }
      if bare_operands.length > 1 || bare_operands.any? { |operand| operand != node[1] } ||
          direct_atoms.any? { |atom| atom != bare_operands.first }
        failures << 'indirect call has ambiguous table-index operands'
        function['indirect_call_count'] += 1
        return nil
      end
      operand = bare_operands.first || '0'
      table_index = resolve_table_index(operand, tables, failures,
        "indirect call in #{function['key']}")
      function['indirect_call_count'] += 1
      table_index && tables.find { |row| row['index'] == table_index }
    end
    private_class_method :resolve_call_table

    def walk(node, &block)
      return unless node.is_a?(Array)
      yield node
      node.each { |child| walk(child, &block) if child.is_a?(Array) }
    end
    private_class_method :walk

    def path_to(from, target, adjacency)
      return nil unless from && target
      queue = [from]
      previous = {from => nil}
      until queue.empty?
        current = queue.shift
        if current == target
          path = []
          cursor = target
          while cursor
            path << cursor
            cursor = previous[cursor]
          end
          return path.reverse
        end
        adjacency[current].each do |next_key|
          next if previous.key?(next_key)
          previous[next_key] = current
          queue << next_key
        end
      end
      nil
    end
    private_class_method :path_to

    def unquote(value)
      return value unless value.is_a?(String) && value.start_with?('"') && value.end_with?('"')
      value[1...-1].gsub(/\\([\\"])/, '\\1')
    end
    private_class_method :unquote

    def reject_reference_globals(children, failures)
      children.each do |child|
        next unless child['head'] == 'global' || child['head'] == 'import'
        ast = child['ast'] || RuntimeSourceLoaderBoundary.parse_form(child.fetch('text'))
        nodes = if child['head'] == 'global'
          [ast]
        else
          ast.drop(3).select { |node| node.is_a?(Array) && node[0] == 'global' }
        end
        nodes.each do |global|
          if contains_reference_type?(global)
            failures << 'reference-valued global may expose or relay a private function reference'
          end
        end
      end
    end
    private_class_method :reject_reference_globals

    def contains_reference_type?(node)
      return false unless node.is_a?(Array)
      node.any? do |child|
        child == 'funcref' || child == 'externref' ||
          child.is_a?(Array) && contains_reference_type?(child)
      end
    end
    private_class_method :contains_reference_type?
  end
end
