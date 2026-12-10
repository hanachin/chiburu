# frozen_string_literal: true
require_relative 'continuation_site_effects_ir'
module ChiburuPrototype
  module ModuleIR
    # Construction-time placement facts. No opcode body or writer is retained.
    class IREPContinuationPlacement
      KEYS=%i[replay status position transfer call run].freeze
      attr_reader :index,:site,:effects
      def initialize(irep:,index:,effects:,site:nil)
        raise Invalid,'invalid continuation location' unless [irep,index].all? { |n| n.is_a?(Integer) && n>=0 }
        raise Invalid,'invalid continuation effects' unless effects.is_a?(Hash) && effects.keys.sort==KEYS.sort && effects.values.all? { |v| v==true || v==false }
        raise Invalid,'invalid continuation site' unless site.nil? || (site.instance_of?(SourceSite) && site.origin['irep']==irep && site.origin['at']==index)
        @index=index;@site=site
        @effects=site ? ContinuationSiteEffects.merge(effects,site) : effects.dup.freeze
        freeze
      end
    end
  end
end
