# frozen_string_literal: true
require_relative '../chiburu/lib/host_entry_assembly_ir'
require_relative '../chiburu/lib/assembly_render_session'
module ChiburuPrototype
  # The WIT compiler consumes the generator's owned Assembly, not its temporary
  # String. Keep that intermediate return explicitly non-executable. The final
  # AssemblyEmission still runs its ordinary independent byte/IR binding check.
  module DeferredAssemblyOutputIR
    SLOT = :chiburu_deferred_assembly_output_ir
    class Ticket
      def initialize(assembly)
        @assembly = assembly
        freeze
      end
      def assembly = @assembly
      private_class_method :new
    end
    class Session
      def initialize(typed_frames: false)
        @render_session = ModuleIR::AssemblyRenderSession.new
        @tickets = {}.compare_by_identity
        @constructing = false
        @deferred = 0
        @typed_frames = typed_frames
        @frame_writer = TypedFunctionOutputIR::Writer.new if typed_frames
        @frame_outputs = @frame_fallbacks = 0
      end
      def render_session = @render_session
      def constructing? = @constructing
      def typed_frames? = @typed_frames
      def frame_text(field)
        if TypedFunctionOutputIR.canonical_frame?(field) && (text=@frame_writer.write(field.definition))
          @frame_outputs += 1
          return text
        end
        @frame_fallbacks += 1
        ModuleIR::IREPFrameWatWriter.new.write(field.value,id:field.options.fetch(:id))
      end
      def within
        previous = Thread.current[SLOT]
        Thread.current[SLOT] = self
        yield
      ensure
        Thread.current[SLOT] = previous
      end
      def construction
        raise ModuleIR::Invalid, 'nested deferred generator output' if @constructing
        @constructing = true
        yield
      ensure
        @constructing = false
      end
      def defer(assembly)
        raise ModuleIR::Invalid, 'owned Assembly required' unless assembly.instance_of?(ModuleIR::Assembly)
        ticket = Ticket.send(:new, assembly)
        @tickets[ticket] = assembly
        @deferred += 1
        ticket
      end
      def bind(ticket, assembly)
        unless ticket.instance_of?(Ticket) && @tickets[ticket].equal?(assembly) && ticket.assembly.equal?(assembly)
          raise ModuleIR::Invalid, 'deferred output belongs to another Assembly or generation'
        end
        ticket
      end
      def stats = @render_session.stats.merge('deferred_module_writes'=>@deferred,
        'typed_frame_outputs'=>@frame_outputs,'typed_frame_fallbacks'=>@frame_fallbacks,
        'typed_frame_output_enabled'=>@typed_frames).freeze
    end
    module Writer
      def write(assembly)
        scope = Thread.current[SLOT]
        scope && scope.constructing? ? scope.defer(assembly) : super
      end
      def write_field(field)
        scope=Thread.current[SLOT]
        return super unless scope && scope.typed_frames? && field.style==:frame
        render=Thread.current[ModuleIR::AssemblyRenderSession::KEY]
        render ? render.field(field) { scope.frame_text(field) } : scope.frame_text(field)
      end
    end
    module EmissionFactory
      def new(bytes, assembly:)
        scope = Thread.current[SLOT]
        scope && scope.constructing? ? scope.bind(bytes, assembly) : super
      end
    end
    module RenderSessionFactory
      def new(*args, **options)
        scope = Thread.current[SLOT]
        scope && args.empty? && options.empty? ? scope.render_session : super
      end
    end
  end
  ModuleIR::AssemblyWatWriter.prepend(DeferredAssemblyOutputIR::Writer)
  ModuleIR::AssemblyEmission.singleton_class.prepend(DeferredAssemblyOutputIR::EmissionFactory)
  ModuleIR::AssemblyRenderSession.singleton_class.prepend(DeferredAssemblyOutputIR::RenderSessionFactory)
end
