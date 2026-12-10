# frozen_string_literal: true
require_relative 'program'
require_relative 'dependency_graph'
require_relative '../chiburu/lib/closed_entry_effect_slice'

module ChiburuPrototype
  module RubyIR
    # Pre-lowering candidate discovery. No emitter, WAT or native audit input.
    # Unknown execution is a fallback, never an empty reachable set.
    class ClosedEntryFrontier
      class Graph < DependencyGraph
        def initialize(program, ids)
          @program=program
          @semantic_binding=self.class.semantic_binding
          @reused_functions=0
          @functions=ids.to_h { |id| [id,build(program.functions.fetch(id))] }.freeze
          freeze
        end
      end
      def self.analyze(program)
        raise ArgumentError,'Program required' unless program.instance_of?(Program)
        proof=ClosedEntryEffectSlice.new(program.snapshot).prove
        all=program.functions.keys.sort
        unless proof['supported']
          return RubyIR.copy({'supported'=>false,'reason'=>proof['reason'],
            'retained_ireps'=>all,'candidate_removed_ireps'=>[],
            'deletion_authority'=>false,'generation_required'=>false})
        end
        executed=proof.fetch('executed_ireps')
        snapshot=program.snapshot
        helpers=snapshot.fetch('core_fixed_definitions',{}).values.map { |row| row.fetch('id') } +
          snapshot.fetch('native_enum_step_definitions',{}).values
        retained=(executed+helpers).uniq.sort
        raise Invalid,'unknown helper target' unless (retained-all).empty?
        graph=Graph.new(program,executed)
        slices=executed.to_h do |id|
          function=program.functions.fetch(id)
          seeds=function.instructions.select { |i| i.opcode=='RETURN' }.map(&:id)
          [id,graph.backward_slice(seeds)]
        end
        RubyIR.copy({'supported'=>true,'program_digest'=>program.digest,
          'executed_ireps'=>executed,'retained_ireps'=>retained,
          'candidate_removed_ireps'=>all-retained,'closed_entry'=>proof,
          'dependency_graph_function_count'=>graph.functions.size,'slices'=>slices,
          'generation_required'=>false,'deletion_authority'=>false,
          'remaining_obligations'=>['Host/native implementation IR binding',
            'reference and retained data verification before body selection'],
          'reuse_policy'=>'no cross-run fact reuse; analyze the current immutable Program'})
      end
    end
  end
end
