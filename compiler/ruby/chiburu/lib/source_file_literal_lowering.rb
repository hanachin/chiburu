# frozen_string_literal: true
require 'digest'
require_relative 'mruby_source_syntax'

module ChiburuPrototype
  # Bind Prism's __FILE__ pseudo literal to the source file's canonical path
  # before compiling from an importer-owned temporary file. Other source text,
  # including comments and ordinary string contents, is left byte-for-byte.
  class SourceFileLiteralLowering
    attr_reader :source, :manifest, :input_sha256, :transformed_sha256

    def initialize(path, source)
      @path=File.expand_path(path)
      @source=source.dup.force_encoding(Encoding::UTF_8)
      @input_sha256=Digest::SHA256.hexdigest(@source.b)
      parsed=MrubySourceSyntax.parse(@source,filepath:@path)
      unless parsed.success?
        raise ArgumentError,"#{@path}: source-file literal parse failed: #{parsed.errors.map(&:message).join('; ')}"
      end
      replacements=[]
      nodes=[parsed.value]
      until nodes.empty?
        node=nodes.pop
        if node.is_a?(Prism::SourceFileNode)
          replacements << [node.location.start_offset,node.location.end_offset,@path.dump.b,node]
        else
          nodes.concat(node.compact_child_nodes)
        end
      end
      bytes=@source.b.dup
      ordered=replacements.sort_by{|start,_,_,_|start}
      @manifest=ordered.map do |start,finish,replacement,node|
        old=bytes.byteslice(start,finish-start)
        {'kind'=>'source_file_literal','source_path'=>@path,
          'line'=>node.location.start_line,'column'=>node.location.start_column,
          'start_offset'=>start,'end_offset'=>finish,
          'original_text_sha256'=>Digest::SHA256.hexdigest(old),
          'replacement_sha256'=>Digest::SHA256.hexdigest(replacement)}
      end
      ordered.reverse_each{|start,finish,replacement,_node|bytes[start...finish]=replacement}
      @source=bytes.force_encoding(Encoding::UTF_8)
      @transformed_sha256=Digest::SHA256.hexdigest(@source.b)
      @manifest.each do |row|
        row['input_sha256']=@input_sha256
        row['transformed_sha256']=@transformed_sha256
      end
    end
  end
end
