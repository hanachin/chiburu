# frozen_string_literal: true
require 'digest'
require_relative '../chiburu/lib/mruby_source_syntax'

module ChiburuPrototype
  module RubyIR
    # mruby 4 treats a trailing backslash in single-quoted heredocs as a
    # continued line, including the terminator. Encode Prism's literal bytes
    # as an ordinary quoted string. Keep every source newline for __LINE__.
    class HeredocLiteralLowering
      attr_reader :source, :manifest, :input_sha256, :transformed_sha256
      def initialize(path, source)
        @input_sha256=Digest::SHA256.hexdigest(source.b)
        parsed=MrubySourceSyntax.parse(source,filepath:path)
        raise ArgumentError,'invalid source before heredoc lowering' unless parsed.success?
        replacements=[];@manifest=[];nodes=[parsed.value]
        until nodes.empty?
          node=nodes.pop
          nodes.concat(node.compact_child_nodes)
          next unless node.is_a?(Prism::StringNode) && node.opening_loc&.slice&.match?(/\A<<[-~]?'/)
          opening=node.opening_loc;content=node.content_loc;closing=node.closing_loc
          replacements << [opening.start_offset,opening.end_offset,node.unescaped.dump]
          erased=source.b.byteslice(content.start_offset,closing.end_offset-content.start_offset)
          replacements << [content.start_offset,closing.end_offset,"\n"*erased.count("\n")]
          @manifest << {'line'=>opening.start_line,'start_offset'=>opening.start_offset,
            'end_offset'=>closing.end_offset,'literal_sha256'=>Digest::SHA256.hexdigest(node.unescaped.b)}
        end
        @source=source.b.dup
        replacements.sort_by(&:first).reverse_each{|start,finish,text|@source[start...finish]=text.b}
        @source.force_encoding(source.encoding)
        raise ArgumentError,'invalid source after heredoc lowering' unless MrubySourceSyntax.parse(@source,filepath:path).success?
        raise ArgumentError,'heredoc lowering changed line count' unless @source.count("\n")==source.count("\n")
        @transformed_sha256=Digest::SHA256.hexdigest(@source.b)
      end
    end
  end
end
