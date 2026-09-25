# frozen_string_literal: true
require 'prism'
module Chiburu
  class FocusEntry
    def self.analyze(source)
      parsed=Prism.parse(source)
      raise ArgumentError, parsed.errors.map(&:message).join('; ') unless parsed.success?
      top=parsed.value.statements.body;calls=[]
      visit=lambda do |node|
        if node.is_a?(Prism::CallNode)&&node.name==:focus&&node.receiver.is_a?(Prism::ConstantReadNode)&&node.receiver.name==:Chiburu
          calls<<node
        end
        node.compact_child_nodes.each{|child|visit.call(child)}
      end
      visit.call(parsed.value)
      return {kind:'none',snapshot_safe:false} if calls.empty?
      call=calls.first
      unless calls.size==1&&top.include?(call)&&call.block.nil?&&!call.safe_navigation?&&(call.arguments.nil?||call.arguments.arguments.empty?)
        raise ArgumentError,'Chiburu.focus must be one top-level call without arguments or a block'
      end
      {kind:'explicit_focus',boundary:'after focus returns nil',line:call.location.start_line,offset:call.location.start_offset,snapshot_safe:false}
    end
  end
end
