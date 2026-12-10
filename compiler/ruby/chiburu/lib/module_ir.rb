# frozen_string_literal: true
require 'digest'
require 'json'
require 'set'

module ChiburuPrototype
  # Backend-independent module structure. No WAT text, offsets, or symbol names
  # are accepted as executable bodies. This is not yet the production compiler.
  module ModuleIR
    VERSION = 1
    TYPES = %i[i32 i64 f32 f64].freeze
    class Invalid < StandardError; end

    # Only copies made here are certified. A caller's merely frozen container
    # can still contain mutable or unsupported children and must be traversed.
    EMPTY_HASH = {}.freeze
    EMPTY_ARRAY = [].freeze
    IMMUTABLE_COPIES = ObjectSpace::WeakMap.new
    FUNCTION_STRUCTURES = ObjectSpace::WeakMap.new
    def self.freeze_copy(value, certify: true)
      case value
      when String
        value.instance_of?(String) && value.frozen? ? value : value.dup.freeze
      when Hash, Array
        return EMPTY_HASH if value.instance_of?(Hash) && value.empty?
        return EMPTY_ARRAY if value.instance_of?(Array) && value.empty?
        return value if value.frozen? && IMMUTABLE_COPIES[value]
        copy = case value
        when Hash
          value.each_with_object({}) { |(k,v), out| out[freeze_copy(k, certify: false)] = freeze_copy(v, certify: false) }.freeze
        when Array then value.map { |v| freeze_copy(v, certify: false) }.freeze
        else value.dup.freeze
        end
        IMMUTABLE_COPIES[copy] = true if certify
        copy
      when Integer, Symbol, NilClass, TrueClass, FalseClass then value
      else raise Invalid, "unsupported IR metadata #{value.class}"
      end
    end

    # Structural facts belong to an exact immutable function, never its name
    # or output digest. Replacing a function naturally invalidates its facts.
    def self.function_structure(function)
      cached = FUNCTION_STRUCTURES[function]
      return cached if cached
      references = {}; constants = Hash.new(0); indirect = false
      reusable = function.instance_of?(Function) && function.frozen? && function.body.frozen?
      function.each_instruction do |instruction|
        reusable &&= instruction.instance_of?(Instruction) && instruction.frozen? && instruction.arguments.frozen? && instruction.bodies.frozen? && instruction.bodies.all?(&:frozen?)
        indirect ||= instruction.op == :call_indirect
        constants[instruction.arguments.first] += 1 if instruction.op == :i32_const && instruction.arguments.first >= 0
        instruction.arguments.each do |ref|
          next unless ref.is_a?(Ref)
          reusable &&= ref.instance_of?(Ref) && ref.frozen?
          (references[ref.kind] ||= {})[ref.id] = ref
        end
      end
      summary = {references: references.values.flat_map(&:values).freeze,
        i32_constants: constants.freeze, indirect_call: indirect}.freeze
      FUNCTION_STRUCTURES[function] = summary if reusable
      summary
    end

    # References use semantic IDs. WAT identifiers are assigned by the writer.
    class Ref
      attr_reader :kind, :id
      def initialize(kind, id)
        raise Invalid, 'invalid reference kind' unless %i[function global memory data table type].include?(kind)
        raise Invalid, 'reference ID must be a nonempty String' unless id.is_a?(String) && !id.empty?
        @kind, @id = kind, id.dup.freeze
        freeze
      end
      def record = {kind: kind, id: id}
    end

    class Instruction
      attr_reader :op, :arguments, :bodies, :results, :origin
      SIMPLE = %i[drop select return unreachable nop].freeze
      CONTROL = %i[block loop if].freeze
      INDEXED = %i[local_get local_set local_tee br br_if].freeze
      REFERENCED = {call: :function, global_get: :global, global_set: :global,
                    memory_size: :memory, memory_grow: :memory, data_address: :data}.freeze
      NUMERIC = TYPES.flat_map do |type|
        operations = type.to_s.start_with?('i') ?
          %w[const eqz eq ne lt_s lt_u gt_s gt_u le_s le_u ge_s ge_u clz ctz popcnt add sub mul div_s div_u rem_s rem_u and or xor shl shr_s shr_u rotl rotr] :
          %w[const eq ne lt gt le ge abs neg ceil floor trunc nearest sqrt add sub mul div min max copysign]
        operations.map { |operation| "#{type}_#{operation}".to_sym }
      end.freeze
      MEMORY = {
        i32_load: [:i32, 4, :load], i64_load: [:i64, 8, :load],
        f32_load: [:f32, 4, :load], f64_load: [:f64, 8, :load],
        i32_load8_s: [:i32, 1, :load], i32_load8_u: [:i32, 1, :load],
        i32_load16_s: [:i32, 2, :load], i32_load16_u: [:i32, 2, :load],
        i64_load8_s: [:i64, 1, :load], i64_load8_u: [:i64, 1, :load],
        i64_load16_s: [:i64, 2, :load], i64_load16_u: [:i64, 2, :load],
        i64_load32_s: [:i64, 4, :load], i64_load32_u: [:i64, 4, :load],
        i32_store: [:i32, 4, :store], i64_store: [:i64, 8, :store],
        f32_store: [:f32, 4, :store], f64_store: [:f64, 8, :store],
        i32_store8: [:i32, 1, :store], i32_store16: [:i32, 2, :store],
        i64_store8: [:i64, 1, :store], i64_store16: [:i64, 2, :store], i64_store32: [:i64, 4, :store]
      }.transform_values(&:freeze).freeze
      CONVERSIONS = {
        i32_wrap_i64: [:i64, :i32], i64_extend_i32_s: [:i32, :i64], i64_extend_i32_u: [:i32, :i64],
        i32_reinterpret_f32: [:f32, :i32], i64_reinterpret_f64: [:f64, :i64],
        f32_reinterpret_i32: [:i32, :f32], f64_reinterpret_i64: [:i64, :f64],
        f32_demote_f64: [:f64, :f32], f64_promote_f32: [:f32, :f64]
      }.merge(%i[i32 i64].product(%i[f32 f64], %i[s u]).to_h { |integer, float, sign| ["#{integer}_trunc_#{float}_#{sign}".to_sym, [float, integer]] }).merge(%i[i32 i64].product(%i[f32 f64], %i[s u]).to_h { |integer, float, sign| ["#{integer}_trunc_sat_#{float}_#{sign}".to_sym, [float, integer]] })
       .merge(%i[f32 f64].product(%i[i32 i64], %i[s u]).to_h { |float, integer, sign| ["#{float}_convert_#{integer}_#{sign}".to_sym, [integer, float]] })
       .transform_values(&:freeze).freeze
      BULK_MEMORY = %i[memory_copy memory_fill].freeze
      FLOAT_BITS = %i[f32_bits f64_bits].freeze
      SUPPORTED = (SIMPLE + CONTROL + INDEXED + REFERENCED.keys + NUMERIC + MEMORY.keys + CONVERSIONS.keys + BULK_MEMORY + FLOAT_BITS + [:call_indirect, :br_table]).freeze
      def initialize(op, arguments: EMPTY_ARRAY, bodies: EMPTY_ARRAY, results: EMPTY_ARRAY, origin: EMPTY_HASH)
        raise Invalid, "unsupported IR opcode #{op}" unless SUPPORTED.include?(op)
        @op = op
        @arguments = arguments.empty? ? EMPTY_ARRAY : arguments.map { |arg| arg.is_a?(Ref) ? arg : ModuleIR.freeze_copy(arg) }.freeze
        @bodies = bodies.empty? ? EMPTY_ARRAY : bodies.map do |body|
          raise Invalid, 'body must contain instructions' unless body.is_a?(Array) && body.all? { |i| i.is_a?(Instruction) }
          body.dup.freeze
        end.freeze
        @results = results.empty? ? EMPTY_ARRAY : results.dup.freeze
        @origin = ModuleIR.freeze_copy(origin)
        validate_shape!
        freeze
      end
      def record
        {op: op, arguments: arguments.map { |a| a.is_a?(Ref) ? a.record : a },
         bodies: bodies.map { |b| b.map(&:record) }, results: results, origin: origin}
      end
      def each(&block)
        yield self
        bodies.each { |body| body.each { |child| child.each(&block) } }
      end
      private
      def validate_shape!
        raise Invalid, 'unsupported result type' unless results.empty? || (results - TYPES).empty?
        if CONTROL.include?(op)
          expected = op == :if ? [1, 2] : [1]
          raise Invalid, 'invalid control bodies' unless expected.include?(bodies.size) && arguments.empty?
        else
          raise Invalid, 'non-control instruction has bodies/results' unless bodies.empty? && results.empty?
          if op == :br_table
            raise Invalid, 'invalid branch table' unless !arguments.empty? && arguments.all? { |arg| arg.is_a?(Integer) && arg >= 0 }
          elsif op == :call_indirect
            signature, table = arguments
            raise Invalid, 'invalid indirect call operands' unless arguments.size == 2 && signature.is_a?(Ref) && signature.kind == :type && table.is_a?(Ref) && table.kind == :table
          elsif FLOAT_BITS.include?(op)
            bits = op == :f32_bits ? 32 : 64
            raise Invalid, 'invalid float bit pattern' unless arguments.size == 1 && arguments[0].is_a?(Integer) && (0...(2**bits)).cover?(arguments[0])
          elsif MEMORY.key?(op)
            ref, offset, alignment = arguments
            natural = MEMORY.fetch(op)[1]
            raise Invalid, 'invalid memory operand' unless arguments.size == 3 && ref.is_a?(Ref) && ref.kind == :memory
            raise Invalid, 'invalid memory offset' unless offset.is_a?(Integer) && (0...(2**32)).cover?(offset)
            raise Invalid, 'invalid memory alignment' unless [1, 2, 4, 8].include?(alignment) && alignment <= natural
          elsif BULK_MEMORY.include?(op)
            count = op == :memory_copy ? 2 : 1
            raise Invalid, 'invalid bulk memory references' unless arguments.size == count && arguments.all? { |arg| arg.is_a?(Ref) && arg.kind == :memory }
          elsif REFERENCED.key?(op)
            raise Invalid, 'wrong reference kind' unless arguments.size == 1 && arguments[0].is_a?(Ref) && arguments[0].kind == REFERENCED.fetch(op)
          elsif INDEXED.include?(op)
            raise Invalid, 'invalid index' unless arguments.size == 1 && arguments[0].is_a?(Integer) && arguments[0] >= 0
          elsif op.to_s.end_with?('_const')
            # Floating-point constants require a bit-pattern representation;
            # reject them until it is implemented instead of rounding them.
            type = op.to_s.split('_').first
            bits = {'i32' => 32, 'i64' => 64}[type]
            raise Invalid, 'integer constant required; floating constants unsupported' unless bits && arguments.size == 1 && arguments[0].is_a?(Integer)
            raise Invalid, 'integer constant out of range' unless (-(2**(bits - 1))...(2**bits)).cover?(arguments[0])
          else
            raise Invalid, 'unexpected immediate operands' unless arguments.empty?
          end
        end
      end
    end

    class Function
      def kind = :function
      attr_reader :id, :params, :results, :locals, :body, :import, :origin
      def initialize(id:, params: [], results: [], locals: [], body: [], import: nil, origin: {})
        @id = Ref.new(:function, id).id
        @params, @results, @locals = [params, results, locals].map { |v| v.dup.freeze }
        raise Invalid, 'unsupported value type' unless ((params + results + locals) - TYPES).empty?
        raise Invalid, 'invalid function body' unless body.all? { |i| i.is_a?(Instruction) }
        @body = body.dup.freeze
        @import, @origin = ModuleIR.freeze_copy(import), ModuleIR.freeze_copy(origin)
        raise Invalid, 'invalid import' if import && !(import.is_a?(Array) && import.size == 2 && import.all? { |s| s.is_a?(String) })
        raise Invalid, 'import has implementation' if import && (!body.empty? || !locals.empty?)
        freeze
      end
      def record = {kind: :function, id: id, params: params, results: results, locals: locals, body: body.map(&:record), import: import, origin: origin}
      def each_instruction(&block) = body.each { |instruction| instruction.each(&block) }
    end

    class Data
      def kind = :data
      attr_reader :id, :memory, :address, :bytes
      def initialize(id:, memory:, address:, bytes:)
        @id = Ref.new(:data, id).id
        raise Invalid, 'data needs a memory reference' unless memory.is_a?(Ref) && memory.kind == :memory
        raise Invalid, 'invalid data address' unless address.is_a?(Integer) && (0...(2**32)).cover?(address)
        @memory, @address, @bytes = memory, address, bytes.b.dup.freeze
        freeze
      end
      def record = {kind: :data, id: id, memory: memory.record, address: address, hex: bytes.unpack1('H*')}
    end

    class Memory
      def kind = :memory
      attr_reader :id, :minimum, :maximum
      def initialize(id:, minimum:, maximum:)
        @id = Ref.new(:memory, id).id
        raise Invalid, 'invalid memory limits' unless minimum.is_a?(Integer) && maximum.is_a?(Integer) && 0 <= minimum && minimum <= maximum && maximum <= 65_536
        @minimum, @maximum = minimum, maximum
        freeze
      end
      def record = {kind: :memory, id: id, minimum: minimum, maximum: maximum}
    end

    class Global
      def kind = :global
      attr_reader :id, :type, :mutable, :value
      def initialize(id:, type:, mutable:, value:)
        @id = Ref.new(:global, id).id
        raise Invalid, 'unsupported global type' unless %i[i32 i64].include?(type)
        raise Invalid, 'global mutability must be boolean' unless [true, false].include?(mutable)
        Instruction.new("#{type}_const".to_sym, arguments: [value])
        @type, @mutable, @value = type, mutable, value
        freeze
      end
      def record = {kind: :global, id: id, type: type, mutable: mutable, value: value}
    end

    class FunctionType
      def kind = :type
      attr_reader :id, :params, :results
      def initialize(id:, params:, results:)
        @id = Ref.new(:type, id).id
        raise Invalid, 'unsupported signature types' unless ((params + results) - TYPES).empty?
        @params, @results = params.dup.freeze, results.dup.freeze
        freeze
      end
      def record = {kind: :type, id: id, params: params, results: results}
    end

    # Closed static table. Dynamic mutation/imported tables remain unsupported;
    # adding them requires expanding both the effect model and retention roots.
    class Table
      def kind = :table
      attr_reader :id, :minimum, :maximum, :elements
      def initialize(id:, minimum:, maximum:, elements: [])
        @id = Ref.new(:table, id).id
        raise Invalid, 'invalid table limits' unless minimum.is_a?(Integer) && (0...2**32).cover?(minimum) && (maximum.nil? || (maximum.is_a?(Integer) && minimum <= maximum && maximum < 2**32))
        raise Invalid, 'invalid table elements' unless elements.size <= minimum && elements.all? { |ref| ref.is_a?(Ref) && ref.kind == :function }
        @minimum, @maximum, @elements = minimum, maximum, elements.dup.freeze
        freeze
      end
      def record = {kind: :table, id: id, minimum: minimum, maximum: maximum, elements: elements.map(&:record)}
    end

    class Program
      attr_reader :definitions, :exports, :start, :assumptions
      def initialize(definitions:, exports:, start: nil, assumptions: {})
        raise Invalid, 'unknown definition' unless definitions.all? { |d| [Function, Data, Memory, Global, FunctionType, Table].any? { |c| d.instance_of?(c) } }
        @definitions = definitions.dup.freeze
        raise Invalid, 'invalid export' unless exports.all? { |name, ref| name.is_a?(String) && ref.is_a?(Ref) && !%i[data type].include?(ref.kind) }
        @exports = exports.to_h { |name, ref| [name.dup.freeze, ref] }.freeze
        @start, @assumptions = start, ModuleIR.freeze_copy(assumptions)
        @index = {}
        definitions.each do |definition|
          key = [definition.kind, definition.id]
          raise Invalid, "duplicate definition #{key}" if @index.key?(key)
          @index[key] = definition
        end
        @index.freeze
        validate!
        freeze
      end
      def fetch(ref) = @index.fetch([ref.kind, ref.id]) { raise Invalid, "unresolved reference #{ref.record}" }
      def record = {version: VERSION, definitions: definitions.map(&:record), exports: exports.transform_values(&:record), start: start&.record, assumptions: assumptions}
      def digest = Digest::SHA256.hexdigest(JSON.generate(record))
      def dependencies(definition)
        case definition
        when Function
          refs = []
          definition.each_instruction { |i| refs.concat(i.arguments.grep(Ref)) }
          refs
        when Data then [definition.memory]
        when Table then definition.elements
        else []
        end
      end
      # Function DCE deliberately preserves all data/globals/memories. A lack of
      # data.address nodes is not evidence that integer pointers cannot reach data.
      def prune_functions
        roots = exports.values + [start].compact + definitions.grep(Table).flat_map(&:elements)
        seen = Set.new
        queue = roots.dup
        until queue.empty?
          ref = queue.pop
          next unless seen.add?([ref.kind, ref.id])
          queue.concat(dependencies(fetch(ref)))
        end
        kept = definitions.reject { |d| d.is_a?(Function) && !d.import && !seen.include?([:function, d.id]) }
        Program.new(definitions: kept, exports: exports, start: start, assumptions: assumptions)
      end
      # This is a structural dependency slice, not instruction liveness or
      # side-effect completeness. No deletion permission is issued by this API.
      def dependency_slice(criterion)
        pending = [criterion]; seen = {}; result = []
        until pending.empty?
          ref = pending.pop
          next if seen[[ref.kind, ref.id]]
          seen[[ref.kind, ref.id]] = true
          item = fetch(ref); result << item
          pending.concat(dependencies(item))
        end
        result.freeze
      end
      private
      def validate!
        exports.each_value { |ref| fetch(ref) }
        if start
          raise Invalid, 'start must reference function' unless start.is_a?(Ref) && start.kind == :function
          function = fetch(start)
          raise Invalid, 'start signature must be empty' unless function.params.empty? && function.results.empty?
        end
        definitions.each do |definition|
          dependencies(definition).each { |ref| fetch(ref) }
          if definition.is_a?(Data)
            raise Invalid, 'data outside initial memory' if definition.address + definition.bytes.bytesize > fetch(definition.memory).minimum * 65_536
          elsif definition.is_a?(Function)
            definition.each_instruction do |instruction|
              if %i[local_get local_set local_tee].include?(instruction.op)
                raise Invalid, 'local index out of range' unless instruction.arguments[0] < definition.params.size + definition.locals.size
              elsif instruction.op == :global_set && !fetch(instruction.arguments[0]).mutable
                raise Invalid, 'write to immutable global'
              end
            end
            validate_branches(definition.body, 1) # implicit function label
            TypeValidator.new(self, definition).validate! unless definition.import
          end
        end
      end
      def validate_branches(body, depth)
        body.each do |instruction|
          if %i[br br_if br_table].include?(instruction.op) && instruction.arguments.any? { |target| target >= depth }
            raise Invalid, 'branch depth out of range'
          end
          instruction.bodies.each { |child| validate_branches(child, depth + 1) }
        end
      end
    end
  end
end
require_relative 'module_ir_type_validator'
