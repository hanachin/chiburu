# frozen_string_literal: true
require_relative 'mruby_source_syntax'
require 'rbs'

module ChiburuPrototype
  # Deliberately small inline subset: full method types immediately above def.
  # Ruby syntax is parsed, never executed. No intermediate .rbs is generated.
  class InlineRbsContracts
    def self.read(text)
      parsed = MrubySourceSyntax.parse(text)
      raise ArgumentError, 'invalid annotated Ruby source' unless parsed.success?
      comments = parsed.comments.to_h { |c| [c.location.start_line, c.location.slice] }
      methods = {}
      visit = lambda do |node, scope|
        return unless node
        case node
        when Prism::ClassNode, Prism::ModuleNode
          name = node.constant_path.full_name
          owner = name.start_with?('::') ? name.delete_prefix('::') : (scope + [name]).join('::')
          visit.call(node.body, owner.split('::'))
        when Prism::DefNode
          line = node.location.start_line - 1
          types = []
          while (comment = comments[line]) && (match = comment.match(/\A#\s*@rbs\s+(\(.*|\[.*)\s*\z/))
            types.unshift(RBS::Parser.parse_method_type(match[1]))
            line -= 1
          end
          unless types.empty?
            raise ArgumentError, 'inline method needs a lexical owner' if scope.empty?
            if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
              raise ArgumentError, 'unsupported inline singleton receiver'
            end
            mapping = "#{node.receiver ? 'SingletonClass:' : ''}#{scope.join('::')}##{node.name}"
            raise ArgumentError, "duplicate inline method #{mapping}" if methods.key?(mapping)
            methods[mapping] = types.freeze
          end
          # Nested defs do not inherit the containing method's annotations.
        when Prism::SingletonClassNode
          raise ArgumentError, 'inline singleton class is unsupported' if node.location.slice.include?('@rbs')
        else
          node.compact_child_nodes.each { |child| visit.call(child, scope) }
        end
      end
      visit.call(parsed.value, [])
      methods.freeze
    end
  end
end
