# frozen_string_literal: true
require_relative '../chiburu/lib/runtime_source_loader_boundary'
require_relative 'native_runtime_edge_audit_ir'

module ChiburuPrototype
  # Preserve the existing loader-boundary algorithm and source/context gates;
  # supply its diagnostic tree view from the exact audited ModuleIR instead.
  module RuntimeSourceLoaderBoundaryIR
    REQUIRED = %w[vm_send vm_constant vm_object_lexical_constant_checked vm_object_constant_get hce_raw_app_call].freeze
    module_function

    def ast(node)
      node.children.map { |child| child.instance_of?(NativeRuntimeEdgeAudit::Analyzer::Node) ? ast(child) : child }
    end

    def children(index)
      function_index = 0
      rows = index.assembly.fields.map do |field|
        definition = field.definition
        if definition.instance_of?(ModuleIR::Function)
          if definition.import
            form = ['import', *definition.import.map { |value| JSON.generate(value) }, ['func', "$#{definition.id}"]]
            next {'head'=>'import', 'name'=>nil, 'ast'=>form}
          end
          span = index.spans.fetch(function_index)
          function_index += 1
          exports = field.exports.keys
          if REQUIRED.include?(definition.id) || exports.include?('app_call')
            raise ModuleIR::Invalid, 'loader boundary requires the reviewed folded runtime functions' unless field.style == :native
          end
          raise ModuleIR::Invalid, 'non-native inline function export is unsupported' if field.style != :native && !exports.empty?
          body = ast(index.functions.fetch(span.name))
          body.insert(2, *exports.map { |name| ['export', JSON.generate(name)] })
          name = field.style == :native && definition.id.start_with?('__native_export_') ? nil : "$#{definition.id}"
          {'head'=>'func', 'name'=>name, 'ast'=>body, 'text'=>index.function_texts.fetch(span.name)}
        else
          name = case definition
          when ModuleIR::Data, ModuleIR::Memory then nil
          when ModuleIR::Global
            field.options[:anonymous] || field.style == :native && definition.id.start_with?('__native_export_') ? nil : "$#{definition.id}"
          else "$#{definition.id}"
          end
          {'head'=>definition.kind.to_s, 'name'=>name, 'ast'=>nil}
        end
      end
      {'children'=>rows, 'failures'=>[]}
    end

    module Adapter
      def module_children(wat)
        return super if wat.instance_of?(String)
        index = NativeRuntimeEdgeAuditIR.index_for(wat)
        raise ModuleIR::Invalid, 'loader boundary requires a checked structural emission' unless index
        RuntimeSourceLoaderBoundaryIR.children(index)
      rescue StandardError => error
        {'children'=>[], 'failures'=>["ModuleIR structure scan refused: #{error.class}: #{error.message}"]}
      end
    end
  end
  RuntimeSourceLoaderBoundary.singleton_class.prepend(RuntimeSourceLoaderBoundaryIR::Adapter)
  NativeRuntimeEdgeAuditIR.bind_adapter(RuntimeSourceLoaderBoundaryIR, path: __FILE__)
  NativeRuntimeEdgeAuditIR.bind_adapter(RuntimeSourceLoaderBoundaryIR::Adapter, path: __FILE__)
end
