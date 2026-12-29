# frozen_string_literal: true
require 'digest'
require 'json'
require 'prism'

module ChiburuPrototype
  # mruby emits Regexp.compile for literals, including an RITE-only third
  # operand for /u and /n. CRuby literals do not call Regexp.compile, so lower
  # literal nodes to a source-mapped internal constructor call.
  class RegexpLiteralLowering
    API_PREFIX='__chiburu_regexp_literal_'

    class Visitor < Prism::Visitor
      attr_reader :replacements, :manifest
      def initialize(path,source,stable_tokens=[])
        @stable_tokens = stable_tokens
        @path=path;@source=source;@replacements=[];@manifest=[]
      end
      def visit_regular_expression_node(node)
        closing=node.closing_loc.slice
        delimiter=closing.byteslice(0,1)
        suffix=closing.byteslice(1,closing.bytesize-1).to_s
        encoding=suffix.include?('n') ? 'n' : (suffix.include?('u') ? 'u' : nil)
        flags=0
        suffix.each_char do |flag|
          case flag
          when 'i' then flags|=1
          when 'x' then flags|=2
          when 'm' then flags|=4
          when 'n' then flags|=32
          when 'u' then flags|=16
          when 'o' then nil # only affects repeated interpolation; static literal has none
          else
            raise ArgumentError,"#{@path}:#{node.location.start_line}: unsupported mruby Regexp literal flag #{flag.inspect}"
          end
        end
        token = @stable_tokens[@manifest.size] || Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}:#{node.location.end_offset}:#{encoding}")[0,16]
        selector="#{API_PREFIX}#{token}__"
        pattern=node.unescaped
        pattern_literal=JSON.generate(pattern).gsub('#','\\#')
        replacement="(self.#{selector}(#{pattern_literal},#{flags},#{JSON.generate(token)})"
        original=@source.b.byteslice(node.location.start_offset,node.location.end_offset-node.location.start_offset)
        replacement+="\n"*original.count("\n")+")"
        @replacements << [node.location.start_offset,node.location.end_offset,replacement]
        @manifest << {
          'kind'=>'regexp_literal','encoding'=>encoding,'options'=>flags,
          'synthetic_name'=>selector,'token'=>token,'source_path'=>@path,
          'line'=>node.location.start_line,'column'=>node.location.start_column,
          'start_offset'=>node.location.start_offset,'end_offset'=>node.location.end_offset
        }
        super
      end
      def visit_interpolated_regular_expression_node(node)
        closing=node.closing_loc.slice
        suffix=closing.byteslice(1,closing.bytesize-1).to_s
        if suffix.include?('n') || suffix.include?('u')
          flags=0
          suffix.each_char do |flag|
            case flag
            when 'i' then flags|=1
            when 'x' then flags|=2
            when 'm' then flags|=4
            when 'n' then flags|=32
            when 'u' then flags|=16
            when 'o' then raise ArgumentError,"#{@path}:#{node.location.start_line}: encoded interpolated Regexp with /o is not yet supported"
            else raise ArgumentError,"#{@path}:#{node.location.start_line}: unsupported mruby Regexp literal flag #{flag.inspect}"
            end
          end
          token=Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}:#{node.location.end_offset}:interpolated:#{suffix}")[0,16]
          selector="#{API_PREFIX}#{token}__"
          # Regexp string parts use regexp escape rules; Prism#unescaped gives
          # the exact bytes that belong in the pattern. Embedded expressions
          # stay in their original source form inside a Ruby interpolated
          # string, preserving evaluation order and ordinary to_s coercion.
          pattern=+'"'
          node.parts.each do |part|
            if part.is_a?(Prism::StringNode)
              escaped=JSON.generate(part.unescaped).byteslice(1...-1).gsub('#','\\#')
              pattern << escaped
            else
              pattern << @source.b.byteslice(part.location.start_offset,part.location.end_offset-part.location.start_offset)
            end
          end
          pattern << '"'
          replacement="(self.#{selector}(#{pattern},#{flags},#{JSON.generate(token)})"
          original=@source.b.byteslice(node.location.start_offset,node.location.end_offset-node.location.start_offset)
          replacement+="\n"*original.count("\n")+")"
          @replacements << [node.location.start_offset,node.location.end_offset,replacement]
          @manifest << {
            'kind'=>'regexp_literal','encoding'=>suffix.include?('n') ? 'n' : 'u','options'=>flags,
            'interpolated'=>true,'synthetic_name'=>selector,'token'=>token,'source_path'=>@path,
            'line'=>node.location.start_line,'column'=>node.location.start_column,
            'start_offset'=>node.location.start_offset,'end_offset'=>node.location.end_offset
          }
          return
        end
        super
      end
    end

    attr_reader :source,:manifest,:original_sha256,:transformed_sha256
    def initialize(path,source,source_sha256:nil,original_source:nil,prior_replacements:[],stable_tokens:[])
      @path=File.expand_path(path);@source=source.dup.force_encoding(Encoding::UTF_8)
      @original_source=(original_source || source).dup.force_encoding(Encoding::UTF_8)
      result=Prism.parse(@source,filepath:@path)
      unless result.success?
        raise ArgumentError,"#{@path}: Ruby parse failed: #{result.errors.map(&:message).join('; ')}"
      end
      visitor=Visitor.new(@path,@source,stable_tokens);visitor.visit(result.value)
      @manifest=visitor.manifest
      @original_sha256=source_sha256 || Digest::SHA256.hexdigest(@source.b)
      @manifest.each do |item|
        start=original_offset(item.fetch('start_offset'),prior_replacements)
        finish=original_offset(item.fetch('end_offset'),prior_replacements)
        prefix=@original_source.b.byteslice(0,start)
        item['start_offset']=start;item['end_offset']=finish
        item['line']=prefix.count("\n")+1
        last_newline=prefix.rindex("\n")
        item['column']=start-(last_newline ? last_newline+1 : 0)
      end
      @manifest.each{|row|row['original_sha256']=@original_sha256}
      bytes=@source.b.dup
      visitor.replacements.sort_by(&:first).reverse_each{|start,finish,replacement|bytes[start...finish]=replacement.b}
      @source=bytes.force_encoding(Encoding::UTF_8)
      @transformed_sha256=Digest::SHA256.hexdigest(@source.b)
    end

    private
    def original_offset(offset,replacements)
      delta=0
      replacements.sort_by(&:first).each do |start,finish,replacement|
        transformed_start=start+delta
        transformed_finish=transformed_start+replacement.bytesize
        return offset-delta if offset<transformed_start
        return nil if offset<transformed_finish
        delta+=replacement.bytesize-(finish-start)
      end
      offset-delta
    end
  end
end
