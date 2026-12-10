# frozen_string_literal: true
require 'digest'
require 'json'
require_relative 'mruby_source_syntax'
require_relative 'rite_lite'

module ChiburuPrototype
  # mruby 4.0 emits a self-send for some prior keyword parameter reads in a
  # later keyword's default expression. Mark only Prism-confirmed local reads,
  # then change that marked zero-argument self-send into a local register move.
  class KeywordDefaultLocalLowering
    PREFIX='__chiburu_kw_default_local_'

    class Visitor < Prism::Visitor
      attr_reader :replacements,:manifest

      def initialize(path,source)
        @path=path;@source=source;@replacements=[];@manifest=[]
      end

      def visit_parameters_node(node)
        earlier=[]
        node.keywords.each do |parameter|
          if parameter.is_a?(Prism::OptionalKeywordParameterNode)
            collect_reads(parameter.value,earlier) if parameter.value
            earlier << parameter.name.to_s
          elsif parameter.is_a?(Prism::RequiredKeywordParameterNode)
            earlier << parameter.name.to_s
          end
        end
        super
      end

      private

      def collect_reads(root,earlier)
        nodes=[root]
        until nodes.empty?
          node=nodes.pop
          next if node.nil? || node.is_a?(Prism::BlockNode) || node.is_a?(Prism::LambdaNode) ||
            node.is_a?(Prism::DefNode)
          if node.is_a?(Prism::LocalVariableReadNode) && node.depth==0 && earlier.include?(node.name.to_s)
            token=Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}:#{node.name}")[0,16]
            marker="#{PREFIX}#{token}__"
            original=@source.b.byteslice(node.location.start_offset,node.location.end_offset-node.location.start_offset)
            @replacements << [node.location.start_offset,node.location.end_offset,marker]
            @manifest << {
              'kind'=>'keyword_default_local_read','source_path'=>@path,
              'local_name'=>node.name.to_s,'depth'=>node.depth,'synthetic_name'=>marker,
              'token'=>token,'line'=>node.location.start_line,'column'=>node.location.start_column,
              'start_offset'=>node.location.start_offset,'end_offset'=>node.location.end_offset,
              'original'=>original.force_encoding(Encoding::UTF_8)
            }
          end
          node.compact_child_nodes.each{|child|nodes << child}
        end
      end
    end

    attr_reader :source,:manifest,:replacements,:original_sha256,:transformed_sha256

    def initialize(path,source)
      @path=File.expand_path(path);@source=source.dup.force_encoding(Encoding::UTF_8)
      parsed=MrubySourceSyntax.parse(@source,filepath:@path)
      raise ArgumentError,"#{@path}: Ruby parse failed: #{parsed.errors.map(&:message).join('; ')}" unless parsed.success?
      visitor=Visitor.new(@path,@source);visitor.visit(parsed.value)
      @manifest=visitor.manifest;@replacements=visitor.replacements
      @original_sha256=Digest::SHA256.hexdigest(@source.b)
      @manifest.each{|row|row['original_sha256']=@original_sha256}
      bytes=@source.b.dup
      @replacements.sort_by(&:first).reverse_each{|start,finish,replacement|bytes[start...finish]=replacement.b}
      @source=bytes.force_encoding(Encoding::UTF_8)
      @transformed_sha256=Digest::SHA256.hexdigest(@source.b)
    end

    # Replace each unique marker SSEND0 with MOVE in the RITE bytes. The two
    # instructions have the same operand geometry; any EXT prefix remains
    # attached and its expanded operand widths are honored.
    def self.normalize_rite(bytes,manifest)
      return bytes if manifest.empty?
      bytes=bytes.dup
      parsed=RiteLite.new(bytes)
      marker_map=manifest.to_h{|row|[row.fetch('synthetic_name'),row.fetch('local_name')]}
      locations=Hash.new{|h,k|h[k]=[]}
      expected=[]
      parsed.records.each do |record|
        record.fetch(:instructions).each do |ins|
          next unless ins[:op]=='SSEND0'
          marker=record.fetch(:symbols).fetch(ins[:args][1])
          locations[marker] << [record,ins] if marker_map.key?(marker)
        end
      end
      marker_map.each do |marker,local_name|
        matches=locations.fetch(marker,[])
        raise Unsupported,"keyword-default local marker #{marker} expected once in RITE (found #{matches.length})" unless matches.length==1
        record,ins=matches.fetch(0)
        local_index=record.fetch(:local_names,[]).index(local_name)
        raise Unsupported,"keyword-default local #{local_name} is absent from marker IREP #{record[:id]}" unless local_index
        target_register=local_index+1
        destination,selector=ins.fetch(:args)
        expected << [record[:id],ins[:pc],destination,target_register]
        extension=ins[:extension]
        format=extension ? RiteLite::EXTENSION_FORMATS.fetch(extension).fetch('BB') : 'BB'
        operand_bytes=format.chars.zip([destination,target_register]).map do |kind,value|
          case kind
          when 'B'
            raise Unsupported,"keyword-default local register #{value} needs operand width expansion" unless (0..255).cover?(value)
            [value].pack('C')
          when 'S'
            raise Unsupported,"keyword-default local register #{value} exceeds 16-bit RITE operand" unless (0..65_535).cover?(value)
            [value].pack('n')
          else raise Unsupported,"unknown keyword-default MOVE operand width #{kind}"
          end
        end.join.b
        irep_start=record.fetch(:position)
        code_start=irep_start+16
        instruction_start=code_start+ins.fetch(:pc)
        opcode_offset=instruction_start+(extension ? 1 : 0)
        move_opcode=Chiburu::OPCODES.index{|name,_format|name=='MOVE'}
        bytes.setbyte(opcode_offset,move_opcode)
        operand_offset=opcode_offset+1
        bytes[operand_offset,operand_bytes.bytesize]=operand_bytes
      end
      normalized=RiteLite.new(bytes)
      expected.each do |irep,pc,destination,register|
        ins=normalized.records.fetch(irep).fetch(:instructions).find{|item|item[:pc]==pc}
        raise Unsupported,"keyword-default local marker did not normalize to MOVE at IREP #{irep} PC #{pc}" unless ins && ins[:op]=='MOVE' && ins[:args]==[destination,register]
      end
      bytes
    end
  end
end
