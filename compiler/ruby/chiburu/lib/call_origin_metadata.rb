# frozen_string_literal: true

require 'digest'
require_relative 'mruby_source_syntax'

module ChiburuPrototype
  # Add source-derived call-origin facts only when the RITE debug line map and
  # Prism AST identify exactly one possible call at an instruction site.
  # Missing, stale, or ambiguous source information deliberately stays unknown.
  module CallOriginMetadata
    class Visitor < Prism::Visitor
      attr_reader :calls

      def initialize
        @calls = Hash.new { |hash, key| hash[key] = [] }
      end

      def visit_call_node(node)
        bare = node.receiver.nil? && node.arguments.nil? && node.block.nil? && node.opening_loc.nil?
        @calls[[node.location.start_line, node.name.to_s]] << {
          'offset' => node.location.start_offset, 'bare_vcall' => bare
        }
        super
      end
    end

    module_function

    def annotate!(snapshot, source, source_path)
      parsed = MrubySourceSyntax.parse(source, filepath: source_path)
      return snapshot unless parsed.success?

      visitor = Visitor.new
      visitor.visit(parsed.value)
      calls = visitor.calls
      digest = Digest::SHA256.hexdigest(source.b)
      records = field(snapshot, 'ireps') || []

      candidate_sites = []
      records.each do |record|
        maps = Array(field(record, 'debug_source_maps'))
        next if maps.empty?

        (field(record, 'instructions') || []).each do |instruction|
          next unless %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(field(instruction, 'op'))
          selector = (field(record, 'symbols') || [])[field(instruction, 'args').fetch(1)]&.to_s
          next unless selector
          location = instruction_line_and_file(maps, field(instruction, 'pc'))
          next unless location
          file, line = location
          next unless same_source?(file, source_path)
          ast_sites = calls[[line, selector]]
          next unless ast_sites&.length == 1 && ast_sites.first['bare_vcall']
          candidate_sites << [instruction, selector, line]
        end
      end

      # A source line and selector must identify exactly one bytecode site too.
      candidate_sites.group_by { |_, selector, line| [line, selector] }.each do |(line, selector), sites|
        next unless sites.length == 1 && field(sites.first.fetch(0), 'op') == 'SSEND0' &&
          calls[[line, selector]]&.length == 1 && calls[[line, selector]].first['bare_vcall']
        instruction = sites.first.fetch(0)
        key = instruction.key?(:op) ? :call_origin : 'call_origin'
        instruction[key] = {
            'kind' => 'bare_vcall', 'source_sha256' => digest,
          'line' => line, 'selector' => selector, 'pc' => field(instruction, 'pc')
        }
      end
      snapshot
    end

    def field(hash, name)
      symbol = name.to_sym
      hash.key?(symbol) ? hash[symbol] : hash[name]
    end
    private_class_method :field

    def instruction_line_and_file(maps, pc)
      map = maps.select { |candidate| candidate['start'].to_i <= pc }.max_by { |candidate| candidate['start'].to_i } || maps.first
      return unless map
      line = Array(map['points']).select { |point| point[0].to_i <= pc }.last&.last
      line && [map['file'], line.to_i]
    end
    private_class_method :instruction_line_and_file

    def same_source?(map_path, source_path)
      return false unless map_path && source_path
      File.expand_path(map_path) == File.expand_path(source_path)
    rescue ArgumentError
      false
    end
    private_class_method :same_source?
  end
end
