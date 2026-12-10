# frozen_string_literal: true
require_relative 'irep_control_ir'; require_relative 'source_site_ir'
require_relative 'irep_value_ir'
require_relative 'irep_enter_ir'
require_relative 'irep_send_ir'
require_relative 'irep_storage_ir'
require_relative 'irep_runtime_ir'
require_relative 'continuation_site_effects_ir'

module ChiburuPrototype
  module ModuleIR
    # A complete dispatch body, including PC/at updates and loop exits.
    # Frame entry, replay setup and event handling belong to the enclosing
    # function and are not silently assumed to be part of this IR.
    class IREPBody
      attr_reader :control, :operations, :elided_pc_updates, :sites
      def self.supported?(op)
        IREPRuntime.supported?(op) || IREPValue.supported?(op) || IREPFlow.supported?(op) || IREPEnter.supported?(op) || IREPSend.supported?(op) || IREPStorage.supported?(op)
      end
      def initialize(control, argument_error_class:, elided_pc_updates: [], send_bindings: nil, continuation: false, runtime_bindings: nil, sites: {}, vcall_sites: [], failures: {})
        raise Invalid, 'control IR required' unless control.instance_of?(IREPControl)
        @control=control
        raise Invalid,'invalid source sites' unless sites.is_a?(Hash) && sites.all? { |n,site| n.is_a?(Integer) && (0...control.instructions.size).cover?(n) && site.instance_of?(SourceSite) && site.origin['irep']==control.irep_id && site.origin['at']==n }
        raise Invalid,'invalid failure operations' unless failures.is_a?(Hash) && failures.all? do |n,failure|
          n.is_a?(Integer) && (0...control.instructions.size).cover?(n) && failure.instance_of?(RuntimeFailure) &&
            !self.class.supported?(control.instructions[n][:opcode]) &&
            failure.origin['irep_id']==control.irep_id && failure.origin['pc']==control.instructions[n][:pc]
        end
        @sites=sites.dup.freeze
        @elided_pc_updates=elided_pc_updates.to_a.sort.freeze
        raise Invalid, 'invalid elided instruction' unless @elided_pc_updates.all? { |i| i.is_a?(Integer) && (0...control.instructions.size).cover?(i) }
        vcall_sites=vcall_sites.to_a
        raise Invalid,'invalid vcall sites' unless vcall_sites.uniq==vcall_sites && vcall_sites.all? { |n| n.is_a?(Integer) && (0...control.instructions.size).cover?(n) && %w[SEND0 SSEND0].include?(control.instructions[n][:opcode]) }
        @operations=control.instructions.map do |instruction|
          op=instruction.fetch(:opcode); args=instruction.fetch(:operands)
          origin={'irep_id'=>control.irep_id,'pc'=>instruction.fetch(:pc),'node_id'=>instruction.fetch(:node_id)}
          if failures.key?(instruction[:index])
            failures.fetch(instruction[:index])
          elsif IREPRuntime.supported?(op)
            raise Invalid,'runtime bindings required' unless runtime_bindings
            IREPRuntime.new(op,args,bindings:runtime_bindings,continuation:continuation,origin:origin)
          elsif IREPSend.supported?(op)
            raise Invalid,'send bindings required' unless send_bindings
            IREPSend.new(op,args,**send_bindings,origin:origin,call_kind:vcall_sites.include?(instruction[:index]) ? :vcall : :normal)
          elsif IREPStorage.supported?(op)
            IREPStorage.new(op,args,continuation:continuation,origin:origin)
          elsif IREPEnter.supported?(op)
            IREPEnter.new(op,args,argument_error_class:argument_error_class,origin:origin)
          elsif IREPFlow.supported?(op)
            IREPFlow.new(op,args,origin:origin)
          else
            IREPValue.new(op,args,origin:origin)
          end
        end.freeze
        forbidden=%w[LOADL DEBUG STOP]
        raise Invalid, 'unsafe PC update elision' unless @elided_pc_updates.all? do |n|
          operation=operations.fetch(n)
          n+1<operations.size && operation.instance_of?(IREPValue) && !sites.key?(n) && !forbidden.include?(operation.opcode)
        end
        freeze
      end
      def lower(locals:, event_depth:, run_depth:, memory: Ref.new(:memory,'linear_memory'))
        [event_depth,run_depth].each { |depth| raise Invalid, 'invalid enclosing label depth' unless depth.is_a?(Integer) && depth >= 0 }
        cases=control.blocks.each_with_index.to_h do |block,index|
          # Remaining case labels plus the invalid-PC block enclose this case.
          nesting=control.starts.size-index
          body=(block[:first]...block[:finish]).flat_map do |n|
            operation=operations.fetch(n); origin=operation.origin
            prefix=n == block[:first] ? [] : [Instruction.new(:call,arguments:[Ref.new(:function,'vm_step')],origin:origin)]
            prefix.concat(position(n,locals,origin)) unless elided_pc_updates.include?(n)
            lowered=if operation.is_a?(IREPFlow)
              operation.lower(locals:locals,event_depth:event_depth+nesting,memory:memory)
            else
              operation.lower.map do |instruction|
                arguments=instruction.arguments
                if instruction.op == :local_get
                  arguments=[locals.fetch(%i[regs self desc].fetch(arguments.first))]
                elsif Instruction::MEMORY.key?(instruction.op)
                  arguments=[memory,*arguments.drop(1)]
                end
                Instruction.new(instruction.op,arguments:arguments,origin:instruction.origin)
              end
            end
            site=sites[n]&.lower_in_body(locals:locals,event_depth:event_depth+nesting,run_depth:run_depth+nesting,memory:memory) || []
            prefix+site+lowered
          end
          tail=block[:finish]-1
          body.concat(position(tail,locals,operations.fetch(tail).origin)) if elided_pc_updates.include?(tail)
          body << Instruction.new(:br,arguments:[run_depth+nesting])
          [block[:first],body]
        end
        control.lower_dispatch(pc_local:locals.fetch(:pc),case_bodies:cases)
      end
      private
      def position(n,locals,origin)
        [Instruction.new(:i32_const,arguments:[n],origin:origin),Instruction.new(:local_set,arguments:[locals.fetch(:at)],origin:origin),
          Instruction.new(:i32_const,arguments:[n+1],origin:origin),Instruction.new(:local_set,arguments:[locals.fetch(:pc)],origin:origin)]
      end
    end

    class IREPBodyWatWriter
      def write(body)
        raise Invalid, 'IREP body required' unless body.instance_of?(IREPBody)
        control=body.control
        labels=control.starts.map { |n| "$instruction_#{n}" }
        targets=control.dispatch_targets.map { |n| n.nil? ? '$invalid' : "$instruction_#{n}" }
        cases=control.blocks.map do |block|
          code=(block[:first]...block[:finish]).map do |n|
            prefix=n == block[:first] ? '' : '(call $vm_step)'
            prefix+=" (local.set $at (i32.const #{n})) (local.set $pc (i32.const #{n+1}))" unless body.elided_pc_updates.include?(n)
            operation=body.operations.fetch(n)
            writer=if operation.instance_of?(IREPRuntime)
              IREPRuntimeWatWriter.new
            elsif operation.instance_of?(IREPSend)
              IREPSendWatWriter.new
            elsif operation.is_a?(IREPFlow)
              IREPFlowWatWriter.new
            else
              IREPValueWatWriter.new
            end
            "#{prefix} #{body.sites[n] ? IREPFlowWatWriter.new.write(body.sites[n]) : ''} #{writer.write(operation)}"
          end.join("\n")
          tail=block[:finish]-1
          update=body.elided_pc_updates.include?(tail) ? "(local.set $at (i32.const #{tail})) (local.set $pc (i32.const #{tail+1}))" : ''
          ") #{code} #{update} (br $run)"
        end.join("\n")
        '(block $invalid '+labels.reverse.map { |label| "(block #{label} " }.join+"(br_table #{targets.join(' ')} $invalid (local.get $pc))"+cases+')'
      end
    end
  end
end
