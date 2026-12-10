# frozen_string_literal: true
require_relative 'source_site_ir'
module ChiburuPrototype
  module ModuleIR
    # Shared structural producer for the ERR and unsupported-opcode exit.
    class RuntimeFailure < IREPFlow
      def initialize(exception_class:,address:,length:,origin:{})
        raise Invalid,'invalid failure binding' unless [exception_class,address,length].all? { |n| n.is_a?(Integer) && (0...2**32).cover?(n) }
        @opcode='RUNTIME_FAILURE'.freeze
        @origin=ModuleIR.freeze_copy(origin)
        @nodes=[set(:status,i32(1)),
          set(:value,call('vm_exception_new',i32(exception_class),call('string_copy',i32(address),i32(length)),i32(1),i64(0),i64(0))),
          set(:target,i64(0)),node(:br,arguments:[:event])].freeze
        freeze
      end
    end
    # Analysis adapter: keep the established operation contract unchanged while
    # combining an exact source site's typed branches with its operation.
    module ContinuationSiteEffects
      module_function
      def merge(operation,site)
        raise Invalid,'typed source site required for continuation placement' unless site.instance_of?(SourceSite)
        effects=site.continuation_effects.dup
        visit=lambda do |node|
          effects[:run]=true if node.op==:br && node.arguments==[:run]
          node.children.each(&visit)
          node.bodies.each { |body| body.each(&visit) }
        end
        site.nodes.each(&visit)
        operation.to_h { |key,value| [key,value || effects.fetch(key)] }.freeze
      end
    end
  end
end
