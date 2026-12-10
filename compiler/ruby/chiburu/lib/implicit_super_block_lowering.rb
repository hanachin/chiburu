# frozen_string_literal: true
require 'digest'
require_relative 'mruby_source_syntax'
require_relative 'rite_lite'
require_relative 'app_keyword_entry'

module ChiburuPrototype
  # mrbc 4 encodes an implicit block argument for `super` in a nested block as
  # an upvar beyond the method Env. Prism lets us identify only implicit
  # SuperNode forms, then RITE metadata resolves that operand to the method's
  # actual incoming block slot.
  class ImplicitSuperBlockLowering
    PREFIX = '__chiburu_implicit_super_block_'

    class Visitor < Prism::Visitor
      attr_reader :replacements, :manifest

      def initialize(path, source)
        @path, @source = path, source
        @replacements, @manifest = [], []
        @method_depth = 0
        @closure_depth = 0
      end

      def visit_def_node(node)
        @method_depth += 1
        old = @closure_depth
        @closure_depth = 0
        super
      ensure
        @closure_depth = old
        @method_depth -= 1
      end

      def visit_block_node(node)
        @closure_depth += 1
        super
      ensure
        @closure_depth -= 1
      end

      def visit_lambda_node(node)
        @closure_depth += 1
        super
      ensure
        @closure_depth -= 1
      end

      def visit_super_node(node)
        if @method_depth.positive? && @closure_depth.positive? && node.block.nil?
          add_marker(node)
        end
        super
      end

      private

      def add_marker(node)
        token = Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}")[0, 16]
        name = "#{PREFIX}#{token}__"
        close = node.rparen_loc
        raise Unsupported, "implicit super marker needs parenthesized arguments at #{@path}:#{node.location.start_line}" unless close
        insertion = close.start_offset
        prefix = node.arguments.nil? || node.arguments.arguments.empty? ? '' : ', '
        @replacements << [insertion, insertion, "#{prefix}&#{name}(nil)"]
        @manifest << {
          'kind'=>'implicit_super_block','source_path'=>@path,
          'synthetic_name'=>name,'token'=>token,
          'line'=>node.location.start_line,'column'=>node.location.start_column,
          'closure_depth'=>@closure_depth,'start_offset'=>node.location.start_offset
        }
      end
    end

    attr_reader :source, :manifest, :original_sha256, :transformed_sha256

    def initialize(path, source)
      @path = File.expand_path(path)
      @source = source.dup.force_encoding(Encoding::UTF_8)
      parsed = MrubySourceSyntax.parse(@source, filepath: @path)
      raise ArgumentError, "#{@path}: Ruby parse failed: #{parsed.errors.map(&:message).join('; ')}" unless parsed.success?
      visitor = Visitor.new(@path, @source)
      visitor.visit(parsed.value)
      @manifest = visitor.manifest
      @original_sha256 = Digest::SHA256.hexdigest(@source.b)
      @manifest.each { |row| row['original_sha256'] = @original_sha256 }
      bytes = @source.b.dup
      visitor.replacements.sort_by(&:first).reverse_each { |start, finish, replacement| bytes[start...finish] = replacement.b }
      @source = bytes.force_encoding(Encoding::UTF_8)
      @transformed_sha256 = Digest::SHA256.hexdigest(@source.b)
    end

    def self.normalize_rite(bytes, manifest)
      return bytes if manifest.empty?
      input_sha256 = Digest::SHA256.hexdigest(bytes)
      bytes = bytes.dup
      rite = RiteLite.new(bytes)
      markers = manifest.to_h { |row| [row.fetch('synthetic_name'), row] }
      locations = Hash.new { |h, k| h[k] = [] }
      rite.records.each do |record|
        record[:instructions].each do |ins|
          next unless ins[:op] == 'SSEND' && ins[:args].length == 3
          name = record[:symbols].fetch(ins[:args][1])
          locations[name] << [record, ins] if markers.key?(name)
        end
      end
      patched = []
      markers.each do |name, row|
        matches = locations.fetch(name, [])
        raise Unsupported, "implicit-super marker #{name} expected once in RITE (found #{matches.length})" unless matches.length == 1
        block_record, ins = matches.first
        raise Unsupported, "implicit-super marker #{name} must compile to a one-argument SSEND" unless ins[:args][2] == 1
        method_record, depth = lexical_method(rite.records, block_record)
        expected_depth = row.fetch('closure_depth') - 1
        raise Unsupported, "implicit-super closure depth mismatch at IREP #{block_record[:id]}: AST #{expected_depth}, RITE #{depth}" unless depth == expected_depth
        enter = method_record[:instructions].find { |item| item[:op] == 'ENTER' }
        raise Unsupported, "implicit-super defining IREP #{method_record[:id]} has no ENTER" unless enter
        slot = AppKeywordEntry.decode(enter[:args].fetch(0)).fetch(:block_slot)
        raise Unsupported, "implicit-super block slot #{slot} outside defining IREP #{method_record[:id]} locals" unless slot < method_record[:nlocals]
        row['source_method_irep_id'] = method_record[:id]
        row['source_closure_irep_id'] = block_record[:id]
        row['source_block_slot'] = slot
        row['source_upvar_depth'] = depth
        row['input_rite_sha256'] = input_sha256
        dest = ins[:args][0]
        if ins[:extension] && !%w[EXT1 EXT2 EXT3].include?(ins[:extension])
          raise Unsupported, "unsupported implicit-super operand extension #{ins[:extension]}"
        end
        fmt = ins[:extension] ? RiteLite::EXTENSION_FORMATS.fetch(ins[:extension]).fetch('BBB') : 'BBB'
        values = [dest, slot, depth]
        encoded = fmt.chars.zip(values).map do |kind, value|
          case kind
          when 'B'
            raise Unsupported, "implicit-super operand #{value} needs width expansion" unless (0..255).cover?(value)
            [value].pack('C')
          when 'S'
            raise Unsupported, "implicit-super operand #{value} exceeds RITE width" unless (0..65_535).cover?(value)
            [value].pack('n')
          else
            raise Unsupported, "unsupported implicit-super operand width #{kind}"
          end
        end.join.b
        opcode = Chiburu::OPCODES.index { |op, _| op == 'GETUPVAR' }
        start = block_record[:position] + 16 + ins[:pc]
        start += 1 if ins[:extension]
        bytes.setbyte(start, opcode)
        bytes[start + 1, encoded.bytesize] = encoded
        patched << [block_record[:id], ins[:pc], values]
      end
      result = RiteLite.new(bytes)
      patched.each do |irep_id, pc, args|
        found = result.records.fetch(irep_id)[:instructions].find { |item| item[:pc] == pc }
        raise Unsupported, "implicit-super marker did not normalize at IREP #{irep_id} PC #{pc}" unless found && found[:op] == 'GETUPVAR' && found[:args] == args
      end
      remaining = result.records.flat_map do |record|
        record[:instructions].filter_map do |ins|
          next unless %w[SSEND SSEND0 SSENDB].include?(ins[:op])
          next unless ins[:args].length > 1
          name = record[:symbols].fetch(ins[:args][1])
          name if markers.key?(name)
        end
      end
      raise Unsupported, "implicit-super marker calls remain after RITE normalization: #{remaining.inspect}" unless remaining.empty?
      manifest.each do |row|
        row['normalized_sha256'] = Digest::SHA256.hexdigest(bytes)
      end
      bytes
    end

    def self.lexical_method(records, block_record)
      parents = {}
      records.each do |parent|
        parent[:children].each_with_index do |child_id, child_index|
          producers = parent[:instructions].select do |ins|
            child_operand = case ins[:op]
                            when 'BLOCK', 'LAMBDA', 'METHOD' then ins[:args][1]
                            when 'TDEF', 'SDEF' then ins[:args][2]
                            else nil
                            end
            !child_operand.nil? && child_operand == child_index
          end
          next if producers.empty?
          raise Unsupported, "IREP #{child_id} has multiple producers in IREP #{parent[:id]}" unless producers.one?
          raise Unsupported, "IREP #{child_id} has multiple lexical parents" if parents.key?(child_id)
          parents[child_id] = [parent, producers.first]
        end
      end
      current = block_record
      depth = 0
      seen = []
      loop do
        raise Unsupported, "implicit-super lexical parent cycle at IREP #{current[:id]}" if seen.include?(current[:id])
        seen << current[:id]
        edge = parents[current[:id]]
        raise Unsupported, "implicit-super IREP #{block_record[:id]} has no lexical closure parent" unless edge
        parent, producer = edge
        if %w[BLOCK LAMBDA].include?(producer[:op])
          depth += 1
          current = parent
        else
          return [current, depth - 1]
        end
      end
    end
    private_class_method :lexical_method
  end
end
