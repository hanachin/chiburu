# frozen_string_literal: true
require "set"
require_relative "opcodes"
require_relative "type_vm"
require_relative "rbs_signatures"

module Chiburu
  class Rite
    NAMED_METHOD_LOOKUPS = %w[send __send__ public_send method instance_method
      singleton_method public_method respond_to? method_defined?
      public_method_defined? private_method_defined? protected_method_defined?
      alias_method remove_method undef_method].freeze
    attr_reader :bytes, :records, :instructions, :type_context, :rbs_signatures

    def initialize(bytes, type_context: nil, rbs: nil)
      @type_context = type_context || {}
      @rbs_signatures = rbs.is_a?(RbsSignatures) ? rbs : (RbsSignatures.new(rbs) if rbs)
      @bytes = bytes.b
      raise ArgumentError, "RITE0400 bytecode is required" unless @bytes.start_with?("RITE0400")
      @records = []
      @instructions = []
      position = 20
      while position + 8 <= @bytes.bytesize
        section = slice(position, 4)
        size = u32(position + 4)
        raise ArgumentError, "invalid RITE section length" if size < 8 || position + size > @bytes.bytesize
        read_records(position + 12, position + size) if section == "IREP"
        position += size
        break if section.start_with?("END")
      end
      raise ArgumentError, "RITE contains no IREP records" if @records.empty?
    end

    def slice(offset, count)
      raise ArgumentError, "bytecode access is out of bounds" if offset.negative? || count.negative? || offset + count > @bytes.bytesize
      @bytes.byteslice(offset, count)
    end

    def u16(offset) = slice(offset, 2).unpack1("n")
    def u32(offset) = slice(offset, 4).unpack1("N")
    def names = @instructions.map { |entry| entry.fetch(:name) }

    # Symbols relevant to execution live in each IREP symbol table. Other RITE
    # sections can contain local-variable/debug names, and constant pools can
    # contain byte sequences that look like symbols; neither should select VM
    # features merely because their spelling matches a Ruby method name.
    def symbols
      @symbols ||= if @type_context[:used_symbols_only]
        result = Set.new(Array(@type_context[:extra_symbols]).map { |name| name.to_s.b })
        @records.each do |record|
          table = tables(record)[:symbols]
          instructions_for(record).each do |instruction|
            SYMBOL_OPERANDS.fetch(instruction[:name], []).each do |operand|
              index = @bytes.getbyte(instruction[:pc] + operand)
              name = table[index]
              result << name if name
            end
          end
        end
        result
      else
        @records.flat_map { |record| tables(record)[:symbols] }.compact.to_set
      end
    end

    def symbol?(name)
      name = name.to_s.b
      symbols.include?(name) || calls.any? { |call| call[:dynamic_name] == name }
    end

    # A class constant (String) does not imply a call to Kernel#String.
    # Narrow only when every encoded occurrence is a symbol-table entry and
    # every use of those entries is a constant read. Unknown/extended cases
    # retain the original conservative selection.
    SYMBOL_OPERANDS = %w[LOADSYM GETGV SETGV GETSV SETSV GETIV SETIV GETCV SETCV
      GETCONST SETCONST GETMCNST SETMCNST SSEND SSEND0 SSENDB SEND SEND0 SENDB
      KEY_P KARG CLASS MODULE DEF TDEF SDEF].to_h { |name| [name, [2]] }
      .merge('ALIAS' => [1, 2], 'UNDEF' => [1]).freeze

    def constant_only_symbol?(name)
      return false if names.any? { |opcode| opcode.start_with?('EXT') }
      name = name.b
      return false if Array(@type_context[:extra_symbols]).any? { |symbol| symbol.to_s.b == name }
      positions = []
      used = false
      @records.each do |record|
        data = tables(record)
        data[:symbols].each_with_index do |symbol, index|
          next unless symbol == name
          uses = instructions_for(record).select do |instruction|
            SYMBOL_OPERANDS.fetch(instruction[:name], []).any? do |operand|
              @bytes.getbyte(instruction[:pc] + operand) == index
            end
          end
          # DCE preserves symbol tables. An entry whose instructions were
          # removed must not turn another record's constant read into a call.
          return false if uses.empty? && !@type_context[:used_symbols_only]
          return false if uses.any? { |instruction| !%w[GETCONST GETMCNST].include?(instruction[:name]) }
          used ||= !uses.empty?
          positions << data[:symbol_positions][index]
        end
      end
      return false unless used
      pattern = [name.bytesize].pack('n') + name + "\0"
      occurrences = []
      offset = 0
      while (position = @bytes.index(pattern, offset))
        occurrences << position
        offset = position + 1
      end
      positions.sort == occurrences
    end

    # Resolve send names in each IREP; preserve whether a literal block is certain.
    def calls
      @calls ||= @records.flat_map { |record| calls_for(record) }
    end

    BUILTIN_OWNER_CONSTANTS = {
      "Array" => :array_class, "Hash" => :hash_class, "String" => :string_class,
      "Range" => :range_class, "Integer" => :integer_class, "Float" => :float_class,
      "Symbol" => :symbol_class, "Proc" => :proc_class, "Struct" => :struct_class,
      "Data" => :data_class, "Set" => :set_class, "Enumerator" => :enumerator_class
    }.freeze
    CLASS_INSTANCE_OWNER = BUILTIN_OWNER_CONSTANTS.values.to_h do |owner|
      [owner, owner.to_s.delete_suffix("_class").to_sym]
    end.freeze

    # Method names grouped by a statically known receiver kind. Calls whose
    # receiver cannot be proven are kept under :unknown and remain conservative.
    # TypeVM handles control-flow joins; unsupported EXT instructions use the
    # legacy straight-line scan below.
    def receiver_method_usage
      @receiver_method_usage ||= type_vm.receiver_method_usage
    end

    def receiver_method_usage_for(record)
      type_vm.receiver_method_usage_for(record)
    end

    # PC/register type facts produced by the Ruby abstract-execution VM.
    # This side table is the first typed-RITE representation; the RITE bytes
    # themselves stay unchanged.
    def type_annotations
      type_vm.receiver_method_usage
      type_vm.annotations
    end

    def typed_calls_for(record)
      instructions = instructions_for(record).to_h { |ins| [ins[:pc], ins[:name]] }
      type_annotations.fetch(record[:position], {}).filter_map do |pc, row|
        next unless row[:method]
        {
          pc: pc, opcode: instructions[pc], method: row[:method],
          receiver: row[:receiver], arguments: row[:arguments], argument_literals: row[:argument_literals]
        }
      end
    end

    def typed_calls
      @typed_calls ||= @records.flat_map { |record| typed_calls_for(record) }
    end

    def observed_types
      type_vm.observed_types
    end

    def hash_key_types
      type_vm.hash_key_types
    end

    def hash_key_types_for(record)
      type_vm.hash_key_types_for(record)
    end

    def branch_outcomes
      type_vm.receiver_method_usage
      type_vm.branch_outcomes
    end

    # A CLASS instruction receives its superclass in the register immediately
    # after the class target. Distinguish actual Array/Hash subclass definitions
    # from unrelated class definitions that merely share Array/Hash symbols
    # elsewhere in the same RITE. Unknown superclass expressions remain
    # conservative.
    def collection_subclass_possible?
      @records.any? do |record|
        symbols = tables(record)[:symbols]
        insns = instructions_for(record)
        insns.each_with_index.any? do |ins, index|
          next false unless ins[:name] == "CLASS"
          class_reg = @bytes.getbyte(ins[:pc] + 1)
          super_reg = class_reg + 1
          previous = insns[0...index].reverse.find { |row| !%w[NOP DEBUG].include?(row[:name]) }
          next true unless previous && @bytes.getbyte(previous[:pc] + 1) == super_reg

          case previous[:name]
          when "LOADNIL"
            false
          when "GETCONST"
            name = symbols[@bytes.getbyte(previous[:pc] + 2)]
            if %w[Array Hash].include?(name)
              true
            elsif BUILTIN_OWNER_CONSTANTS.key?(name)
              false
            else
              true
            end
          else
            true
          end
        end
      end
    end

    def strcat_operand_types
      type_annotations.values.flat_map do |pcs|
        pcs.values.flat_map { |row| Array(row[:strcat_operand]) }
      end.map(&:to_sym).to_set
    end

    def legacy_receiver_method_usage_for(record)
      usage = Hash.new { |h, key| h[key] = Set.new }
      regs = {}
      record_calls = calls_for(record).each
      symbols = tables(record)[:symbols]
      instructions_for(record).each do |ins|
        op = ins[:name]
        pc = ins[:pc]
        a = @bytes.getbyte(pc + 1)
        b = @bytes.getbyte(pc + 2)
        case op
        when "MOVE"
          regs[a] = regs[b]
        when "LOADI8", "LOADINEG", "LOADI__1", "LOADI_0", "LOADI_1", "LOADI_2", "LOADI_3", "LOADI_4", "LOADI_5", "LOADI_6", "LOADI_7", "LOADI16", "LOADI32"
          regs[a] = :integer
        when "LOADSYM", "SYMBOL", "INTERN"
          regs[a] = :symbol
        when "LOADSELF"
          regs[a] = :self
        when "LOADNIL"
          regs[a] = :nil
        when "LOADTRUE", "LOADFALSE"
          regs[a] = :bool
        when "STRING"
          regs[a] = :string
        when "STRCAT"
          regs[a] = :string if regs[a] == :string
        when "ARRAY", "ARRAY2"
          regs[a] = :array
        when "ARYCAT", "ARYPUSH"
          regs[a] = :array if regs[a] == :array
        when "HASH"
          regs[a] = :hash
        when "HASHADD", "HASHCAT"
          regs[a] = :hash if regs[a] == :hash
        when "RANGE_INC", "RANGE_EXC"
          regs[a] = :range
        when "LAMBDA", "BLOCK", "METHOD"
          regs[a] = :proc
        when "GETCONST"
          regs[a] = BUILTIN_OWNER_CONSTANTS[symbols[b]]
        when "ADD", "SUB", "MUL", "DIV", "EQ", "LT", "LE", "GT", "GE"
          method = {"ADD"=>"+", "SUB"=>"-", "MUL"=>"*", "DIV"=>"/", "EQ"=>"==", "LT"=>"<", "LE"=>"<=", "GT"=>">", "GE"=>">="}.fetch(op)
          usage[regs[a] || :unknown] << method
          regs.delete(a)
        when "GETIDX", "GETIDX0"
          usage[regs[a] || :unknown] << "[]"
          regs.delete(a)
        when "SETIDX"
          usage[regs[a] || :unknown] << "[]="
        when "SEND", "SEND0", "SENDB", "SSEND", "SSEND0", "SSENDB"
          call = record_calls.next
          receiver = op.start_with?("SSEND") ? :self : regs[a]
          effective = if NAMED_METHOD_LOOKUPS.include?(call[:method]) && call[:dynamic_name]
            call[:dynamic_name]
          else
            call[:method]
          end
          usage[receiver || :unknown] << effective if effective
          result = nil
          if receiver && CLASS_INSTANCE_OWNER.key?(receiver) && %w[new []].include?(call[:method])
            result = CLASS_INSTANCE_OWNER.fetch(receiver)
          elsif receiver && %w[dup clone itself tap].include?(call[:method]) && !receiver.to_s.end_with?("_class")
            result = receiver
          elsif %w[size length __vm_iter_size count].include?(call[:method])
            result = :integer
          elsif %w[to_s inspect].include?(call[:method])
            result = :string
          elsif %w[nil? empty? key? has_key? include? member? frozen? exclude_end? block_given?].include?(call[:method])
            result = :bool
          end
          regs[a] = result
        when "JMP", "JMPIF", "JMPNOT", "JMPNIL", "JMPUW", "ENTER", "APOST", "SUPER", "CALL", "BLKCALL", "EXT1", "EXT2", "EXT3"
          regs.clear
        when "NOP", "DEBUG", "KEYEND", "SETGV", "SETSV", "SETIV", "SETCV", "SETUPVAR", "SETCONST", "SETMCNST", "ASET", "RETURN", "RETURN_BLK", "RETSELF", "RETNIL", "RETTRUE", "RETFALSE", "BREAK", "STOP"
          # No local receiver fact is created here.
        else
          regs.delete(a) if a
        end
      end
      usage
    end

    def receiver_calls?(owner, names)
      names = Array(names)
      usage = receiver_method_usage
      !(usage[:unknown] & names).empty? || !(usage[owner] & names).empty?
    end

    def type_vm
      @type_vm ||= TypeVM.new(self, context: @type_context, rbs: @rbs_signatures)
    end

    private

    def calls_for(record)
      pool, symbols = tables(record).values_at(:pool, :symbols)
      instructions = instructions_for(record)
      instructions.each_with_index.filter_map do |ins, i|
        next unless %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins[:name])
        pc = ins[:pc]
        previous = i > 0 ? instructions[i - 1] : nil
        if previous && previous[:name].start_with?('EXT')
          next {method: nil, literal_block: false}
        end
        a = @bytes.getbyte(pc + 1)
        symbol = @bytes.getbyte(pc + 2)
        with_block = %w[SENDB SSENDB].include?(ins[:name])
        literal = false
        if with_block && previous && previous[:name] == 'BLOCK'
          c = @bytes.getbyte(pc + 3)
          argc = c & 15
          kw = c >> 4
          block_reg = a + 1 + (argc == 15 ? 1 : argc) + (kw == 15 ? 1 : kw * 2)
          literal = @bytes.getbyte(previous[:pc] + 1) == block_reg
        end
        method = symbols.fetch(symbol)
        dynamic_name = nil
        if NAMED_METHOD_LOOKUPS.include?(method)
          instructions.take(i).reverse_each do |prior|
            break if prior[:name].start_with?('JMP', 'EXT') || %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB CALL SUPER].include?(prior[:name])
            next unless @bytes.getbyte(prior[:pc] + 1) == a + 1
            operand = @bytes.getbyte(prior[:pc] + 2)
            dynamic_name = symbols[operand] if prior[:name] == 'LOADSYM'
            dynamic_name = pool[operand] if prior[:name] == 'STRING'
            break
          end
        end
        {method: method, literal_block: literal, block_argument: with_block, dynamic_name: dynamic_name}
      end
    end

    def instructions_for(record)
      @instructions_by_record ||= {}
      @instructions_by_record[record[:position]] ||= @instructions.select { |ins| ins[:pc]>=record[:code] && ins[:pc]<record[:code]+record[:ilen] }
    end

    def tables(record)
      @tables ||= {}
      @tables[record[:position]] ||= begin
        pos=record[:code]+record[:ilen]+record[:clen]*13
        count=u16(pos); pos+=2
        pool=count.times.map do
          type=@bytes.getbyte(pos); pos+=1
          value=nil
          case type
          when 0,2 then size=u16(pos); value=slice(pos+2,size); pos+=2+size+1
          when 1 then pos+=4
          when 3,5 then pos+=8
          when 7 then size=@bytes.getbyte(pos); pos+=size+2
          else raise ArgumentError, "invalid constant pool entry"
          end
          value
        end
        count=u16(pos); pos+=2
        positions=[]
        symbols=count.times.map do
          positions << pos
          size=u16(pos);pos+=2
          next if size==65535
          name=slice(pos,size);pos+=size+1;name
        end
        {pool:pool,symbols:symbols,symbol_positions:positions}
      end
    end

    def read_records(position, finish)
      while position < finish
        size = u32(position)
        raise ArgumentError, "invalid IREP length" if size < 16 || position + size > finish
        code = position + 16
        length = u32(position + 12)
        raise ArgumentError, "IREP instruction sequence is out of bounds" if code + length > position + size
        @records << {position: position, size: size, code: code, ilen: length,
                     nlocals: u16(position + 4), nregs: u16(position + 6),
                     rlen: u16(position + 8), clen: u16(position + 10)}
        pc = code
        extension = nil
        while pc < code + length
          opcode = @bytes.getbyte(pc)
          width = LENGTHS[opcode]
          raise ArgumentError, "invalid opcode: #{opcode}" unless width
          if extension
            format = OPCODES[opcode][1]
            width += 1 if extension == 115 && format.start_with?("B")
            width += 1 if extension == 116 && format.start_with?("BB")
            width += (format.start_with?("BB") ? 2 : format.start_with?("BS") ? 1 : 0) if extension == 117
          end
          extension = (115..117).include?(opcode) ? opcode : nil
          raise ArgumentError, "instruction extends past the end of the IREP" if pc + width > code + length
          @instructions << {name: OPCODES[opcode][0], pc: pc}
          pc += width
        end
        raise ArgumentError, "extended opcode has no following instruction" if extension
        position += size
      end
    end
  end
end
