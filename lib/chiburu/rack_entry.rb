# frozen_string_literal: true
require 'prism'
require_relative 'focus_entry'
require_relative 'routes'

module Chiburu
  # Rack wiring and legacy $APP compatibility. Specialization uses FocusEntry.
  class RackEntry
    def self.analyze(source)
      focus = FocusEntry.analyze(source)
      parsed = Prism.parse(source)
      raise ArgumentError, parsed.errors.map(&:message).join('; ') unless parsed.success?
      top = parsed.value.statements.body
      calls = []
      walk = lambda do |node|
        return unless node
        if node.is_a?(Prism::CallNode) && node.name == :run &&
            node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :Chiburu
          calls << node
        end
        node.compact_child_nodes.each { |child| walk.call(child) }
      end
      walk.call(parsed.value)
      return {kind: 'explicit_focus_program', focus: focus, snapshot_safe: false} if calls.empty? && focus[:kind] == 'explicit_focus'
      return {kind: 'legacy_global', boundary: nil, snapshot_safe: false} if calls.empty?
      call = calls.first
      unless calls.size == 1 && call.equal?(top.last) && call.block.nil? &&
          !call.safe_navigation? && call.arguments&.arguments&.size == 1 &&
          !call.arguments.arguments.first.is_a?(Prism::SplatNode) &&
          !call.arguments.arguments.first.is_a?(Prism::KeywordHashNode)
        raise ArgumentError, 'Chiburu.run(app) must be one terminal top-level call with one positional argument and no block'
      end
      {kind: 'explicit_run', boundary: nil, focus: focus,
       line: call.location.start_line, offset: call.location.start_offset,
       argument: call.arguments.arguments.first.location.slice,
       snapshot_safe: false}
    end

    def self.combine(runtime, application)
      if Routes.required?(application)
        runtime += "\n" + File.read(File.expand_path('../../runtime/routes.rb', __dir__))
      end
      entry = analyze(application)
      suffix = entry[:kind] == 'legacy_global' ? "\nChiburu.run($APP)\n" : "\n"
      runtime + "\n" + application + suffix
    end
  end
end
