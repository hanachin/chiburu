# frozen_string_literal: true
# Link the canonical VM with an image-relative address space inside the request memory.
# The producer emits folded WAT fields with a top-level declaration at column zero. Memory operations keep their Wasm
# stack signatures, so both flat and folded operands can use the same accessor.
module ChiburuRelativeVMImage
  NAME = 'chiburu:image/v1'
  SECTION = 'chiburu.image.v1'
  SHARED_ADDRESS = 'aot_shared_address'
  # Quoted names and identifiers must not be interpreted as instruction mnemonics.
  TOKENS = /;;[^\n]*|"(?:\\.|[^"\\])*"|\$[^\s()]+|(?<![^\s(])(?:[\w.]+\.(?:load|store|atomic)[\w.]*|memory\.[\w.]+)(?:\s+(?:align|offset)=\d+)*(?=[\s)])/n
  module_function

  def link(wat, token)
    raise 'invalid image identity' unless token.match?(/\A[0-9a-f]{64}\z/)
    raise 'reserved relocation symbols already in use' if wat.match?(/\$(?:image_(?:base|ptr|op_\d+)|owner_alloc)\b/)
    raise 'symbolic module indices required' if wat.match?(/\((?:call|return_call|ref\.func|global\.(?:get|set)) \d/)
    memory = wat.match(/^\(memory \(export "memory"\) (\d+) (\d+)\)$/)
    raise 'expected one canonical memory' unless memory && wat.scan(/^\(memory /).one?
    minimum, maximum = memory.captures.map(&:to_i)
    raise 'unsupported VM memory limits' unless minimum.between?(1, maximum) && maximum <= 1024
    raise 'unexpected canonical module shape' unless wat.start_with?("(module\n") && wat.rstrip.end_with?("\n)")
    metadata = ([minimum, maximum].pack('V2') + [token].pack('H*')).bytes.map { |b| '\\%02x' % b }.join
    out = +"(module\n"
    out << %Q{(import "#{NAME}" "memory" (memory #{minimum} #{maximum}))\n}
    out << %Q{(import "#{NAME}" "base" (global $image_base i32))\n}
    out << %Q{(import "#{NAME}" "alloc" (func $owner_alloc (param i32) (result i32)))\n}
    out << %Q{(@custom "#{SECTION}" "#{metadata}")\n}
    accessors = {}
    allocators = 0
    contents = wat.delete_prefix("(module\n").rstrip.delete_suffix("\n)")
    each_field(contents) do |line|
      if line.start_with?('(func ')
        if line.start_with?("(func $#{SHARED_ADDRESS} ")
          expected = "(func $#{SHARED_ADDRESS} (param $pointer i32) (result i32) (local.get $pointer))"
          raise 'unexpected shared address adapter' unless line.chomp == expected
          out << "(func $#{SHARED_ADDRESS} (param $pointer i32) (result i32) (call $image_ptr (local.get $pointer)))\n"
          next
        end
        if line.start_with?('(func $alloc ')
          allocators += 1
          # Standalone Rack instances retain the canonical allocator.
          # In a shared request the AOT allocator alone advances the heap.
          insertion = /\A(\(func \$alloc \(param \$size i32\) \(result i32\)(?: \(local [^()]+\))*)/
          raise 'unknown VM allocator signature' unless line.match?(insertion)
          line = line.sub(insertion) { |s| s + ' (if (global.get $image_base) (then (return (i32.sub (call $owner_alloc (local.get $size)) (global.get $image_base)))))' }
        end
        out << line.gsub(TOKENS) do |op|
          next op if op.start_with?('"','$',';')
          accessor = accessors[op] ||= begin
            id = "$image_op_#{accessors.size}"
            [id, function(id, op)]
          end
          'call ' + accessor.first
        end
      elsif line.start_with?('(data ')
        match = line.match(/\A\(data \(i32.const (\d+)\) ("(?:\\.|[^"\\])*")\)\s*\z/n)
        raise 'unsupported static data form' unless match && match[1].to_i < minimum * 65536
        out << %Q{(data (i32.add (global.get $image_base) (i32.const #{match[1]})) #{match[2]})\n}
      elsif line.chomp == memory[0]
        out << "(export \"memory\" (memory 0))\n(export \"__chiburu_image_base\" (global $image_base))\n"
      else
        # No raw instruction-bearing fields or unaccounted linear memory references.
        raise 'unsupported VM field in relocatable image' unless line.strip.empty? || line.match?(/\A\((?:import|global|type|table|elem|export) /)
        out << line
      end
    end
    raise 'expected one allocator' unless allocators == 1
    out << "(func $image_ptr (param $p i32) (result i32) " \
           "(if (i32.gt_u (local.get $p) (i32.sub (i32.shl (memory.size) (i32.const 16)) (global.get $image_base))) (then unreachable)) " \
           "(i32.add (global.get $image_base) (local.get $p)))\n"
    accessors.each_value { |_, body| out << body << "\n" }
    out << ")\n"
    out
  end

  # Parentheses inside quoted data or a line comment are not field delimiters.
  def each_field(contents)
    depth = 0
    field = +''
    contents.each_line do |line|
      syntax = line.match?(/[";]/) ? line.gsub(/"(?:\\.|[^"\\])*"|;;[^\n]*/, '') : line
      raise 'block comments unsupported in generated image' if syntax.include?('(;')
      depth += syntax.count('(') - syntax.count(')')
      raise 'unbalanced VM field' if depth.negative?
      field << line
      if depth.zero?
        yield field
        field = +''
      end
    end
    raise 'unterminated VM field' unless depth.zero?
  end

  def function(id, operation)
    ptr = '(call $image_ptr (local.get 0))'
    pages = '(i32.shr_u (global.get $image_base) (i32.const 16))'
    case operation
    when /\A(i32|i64|f32|f64)\.(load(?:8|16|32)?(?:_[su])?|store(?:8|16|32)?)(?: (?:align|offset)=\d+)*\z/
      type, opcode = Regexp.last_match.captures
      if opcode.start_with?('load')
        "(func #{id} (param i32) (result #{type}) (#{operation} #{ptr}))"
      else
        "(func #{id} (param i32 #{type}) (#{operation} #{ptr} (local.get 1)))"
      end
    when 'memory.copy'
      "(func #{id} (param i32 i32 i32) (memory.copy #{ptr} (call $image_ptr (local.get 1)) (local.get 2)))"
    when 'memory.fill'
      "(func #{id} (param i32 i32 i32) (memory.fill #{ptr} (local.get 1) (local.get 2)))"
    when 'memory.size'
      "(func #{id} (result i32) (i32.sub (memory.size) #{pages}))"
    when 'memory.grow'
      "(func #{id} (param i32) (result i32) (local $old i32) (local.set $old (memory.grow (local.get 0))) " \
        "(select (i32.const -1) (i32.sub (local.get $old) #{pages}) (i32.eq (local.get $old) (i32.const -1))))"
    else
      raise "unsupported image memory instruction #{operation}"
    end
  end
end
