# frozen_string_literal: true
require_relative '../chiburu/lib/assembly_pruner_ir'
module ChiburuWIT
  # Exact direct-call reachability on typed assembly. Ruby method/IREP selection
  # remains exclusively the release proof's responsibility.
  module NativeClosure
    def self.apply(assembly)
      selected,report=ChiburuPrototype::ModuleIR::AssemblyPruner.new(functions:[]).closure(assembly)
      if report.fetch('removed_functions').any?{|name|name.start_with?('$vm_aot_')}
        raise 'native closure must not alter the IREP executable partition'
      end
      referenced=Set.new
      selected.function_structures.each_value do |structure|
        structure.fetch(:references).each{|ref|referenced.add(ref.id) if ref.kind==:function}
      end
      selected.exports.each_value{|ref|referenced.add(ref.id) if ref.kind==:function}
      removed=selected.definitions.grep(IR::Function).select{|f|f.import && !referenced.include?(f.id)}.map(&:id)
      unless removed.empty?
        selected=IR::Assembly.new(selected.fields.reject{|f|f.definition.is_a?(IR::Function) && removed.include?(f.definition.id)})
      end
      report['removed_unused_imports']=removed
      [selected,report]
    end
  end
end
