# frozen_string_literal: true
module ChiburuPrototype
  # Syntactic demand roots only. Scan every instruction, including handlers
  # and unobserved branches. Absence can skip a query which only emits results
  # at these sites; presence never establishes receiver, effect or entry facts.
  module AnalysisDemandSites
    CALL_OPS=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    class Index
      attr_reader :instruction_count
      def initialize(record)
        @instruction_count=record.fetch('instructions').length
        @sites=Hash.new{|h,k|h[k]=[]}
        record.fetch('instructions').each_with_index do |row,index|
          next unless CALL_OPS.include?(row.fetch('op'))
          @sites[row.fetch('op')] << [record.fetch('symbols')[row.fetch('args')[1]],index].freeze if row.fetch('args')[1].is_a?(Integer)
        end
        @sites.each_value(&:freeze);@sites.default_proc=nil;@sites.freeze
        freeze
      end
      def query(ops:,selectors: nil)
        raise ArgumentError,'only explicit call opcodes supported' unless (ops-CALL_OPS).empty?
        ops.flat_map{|op|(@sites[op] || []).filter_map{|name,index|index if selectors.nil? || selectors.include?(name)}}.sort.freeze
      end
    end
    def self.note(kind,count)
      RubyIR::AnalysisSession.current&.record_demand_work(kind,count) if defined?(RubyIR::AnalysisSession)
    end
    def self.query(record,ops:,selectors: nil)
      if defined?(RubyIR::AnalysisSession) && (session=RubyIR::AnalysisSession.current)
        result=session.demand_sites(record,ops:ops,selectors:selectors)
        return result unless result.nil?
      end
      Index.new(record).query(ops:ops,selectors:selectors)
    end
  end
end
