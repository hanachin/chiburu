# frozen_string_literal: true
require_relative 'module_assembly_ir'

module ChiburuPrototype
  module ModuleIR
    # One generation owns its immutable rendered fields. Historical and folded
    # versions have different IR identities; neither can overwrite the other.
    class AssemblyRenderSession
      KEY=:chiburu_assembly_render_session
      attr_reader :stats
      def initialize
        @fields={}.compare_by_identity;@modules={}.compare_by_identity;@functions={}.compare_by_identity;@suffixes={}
        @stats={'field_renders'=>0,'field_reuses'=>0,'module_renders'=>0,'module_reuses'=>0,'event_suffix_renders'=>0}
      end
      def function(source,id)
        variants=(@functions[source] ||= {})
        variants[id] ||= yield
      end
      def field(field)
        variants=(@fields[field.value] ||= {})
        key=[field.style,field.options]
        if variants.key?(key)
          @stats['field_reuses']+=1
          return variants.fetch(key)
        end
        text=yield
        @stats['field_renders']+=1
        variants[key]=text.freeze
      end
      def assembly(assembly)
        if @modules.key?(assembly)
          @stats['module_reuses']+=1
          return @modules.fetch(assembly)
        end
        text=yield
        @stats['module_renders']+=1
        @modules[assembly]=text.freeze
      end
      def event_suffix_bytes(frame)
        key=[frame.continuation,frame.full_direct,frame.outlined]
        @suffixes[key] ||= begin
          inline=IREPFrame.new(records:frame.records,instruction_count:frame.instruction_count,
            continuation:frame.continuation,full_direct:frame.full_direct)
          writer=IREPFrameWatWriter.new
          @stats['event_suffix_renders']+=2
          [writer.send(:write_sequence,inline.event).bytesize,writer.send(:write_sequence,frame.event).bytesize].freeze
        end
      end
    end
    module RetainedAssemblyRendering
      def write(assembly)
        session=Thread.current[AssemblyRenderSession::KEY]
        session ? session.assembly(assembly) { super } : super
      end
      def write_field(field)
        session=Thread.current[AssemblyRenderSession::KEY]
        session ? session.field(field) { super } : super
      end
      def section_bytesize(fields)
        fields.sum { |field| write_field(field).bytesize }+[fields.length-1,0].max
      end
      def assembly_bytesize(assembly)
        # The exact module prefix, separators and suffix used by write.
        10+section_bytesize(assembly.fields)
      end
    end
    AssemblyWatWriter.prepend(RetainedAssemblyRendering)
  end
end
