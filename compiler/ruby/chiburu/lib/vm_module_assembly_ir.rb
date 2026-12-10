# frozen_string_literal: true
require_relative 'vm_interpreter_ir'
require_relative 'vm_dispatch_ir'
require_relative 'vm_call_origin_ir'
require_relative 'source_site_ir'

module ChiburuPrototype
  module ModuleIR
    # Final interpreter function owns only typed nodes; compatibility text is
    # registered separately by the generator and never retained in this object.
    class VMAssemblyFunction
      attr_reader :frame,:sites,:call_origin,:dispatch,:function
      def initialize(frame:,sites:,call_origin:,dispatch:,function:)
        raise Invalid,'typed interpreter required' unless frame.instance_of?(VMInterpreter)
        raise Invalid,'typed source sites required' unless sites.is_a?(Array) && sites.all? { |s| s.instance_of?(SourceSite) }
        raise Invalid,'typed call origin required' unless call_origin.instance_of?(VMCallOrigin)
        raise Invalid,'typed dispatch required' unless dispatch.instance_of?(VMDispatch)
        raise Invalid,'typed interpreter function required' unless function.instance_of?(Function) && function.id=='vm_exec_object_body'
        @frame,@sites,@call_origin,@dispatch,@function=frame,sites.dup.freeze,call_origin,dispatch,function
        freeze
      end
      def write
        writer=IREPFlowWatWriter.new
        supported,blocked=sites.partition { |site| site.origin.fetch('kind')!='unsupported' }
        handlers=supported.map { |site| writer.write(site) }.join("\n")+blocked.map { |site| writer.write(site) }.join("\n")
        handlers+=writer.write(call_origin)+VMDispatchWatWriter.new.write(dispatch)
        VMInterpreterWatWriter.new.write(frame,id:'vm_exec_object_body',handlers:handlers,dispatch:VMDispatchWatWriter.new.early(dispatch))
      end
    end
  end
end
