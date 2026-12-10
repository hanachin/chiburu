# frozen_string_literal: true
require 'digest'
require_relative '../chiburu/lib/host_entry_assembly_ir'
require_relative '../chiburu/lib/function_analysis_ir'

module ChiburuPrototype
  # The compiler's Host boundary operates on the retained Assembly. WAT is
  # serialized only for output and for the small, historical runtime source
  # pin; no executable text is parsed to recover declarations or instructions.
  # The source-owned legacy contract and its manifest format remain unchanged.
  module HostCodecIR
    IR = ModuleIR
    CONTRACT = HostCodecEntryContract
    PROFILE_SPEC = CONTRACT::PROFILE_SPEC
    VERSION = CONTRACT::VERSION
    LIB = File.expand_path('../chiburu/lib', __dir__).freeze
    ABI_NAMES = %w[_app_collection_abi _vm_array_abi _vm_hash_abi _vm_string_abi].freeze
    SOURCE_FUNCTIONS = %w[alloc init_header string_copy].freeze
    SOURCE_EXPORTS = %w[alloc_input new_string new_array new_hash].freeze
    OPTIONAL_FUNCTIONS = %w[app_collection_ptr app_hash_new vm_array_data vm_hash_data vm_string_data_p].freeze

    # This certificate can survive Result's String#dup without trusting copied
    # instance variables. Only an original, frozen emission in the identity
    # registry can certify another String's exact bytes and retained IR.
    class Emission < String
      BINDINGS = ObjectSpace::WeakMap.new
      attr_reader :assembly, :input_assembly

      def initialize(input_assembly:, floor:, abi:, source_hash:)
        bytes, transformed, layout = HostCodecIR.render(input_assembly,
          floor: floor, abi: abi, source_hash: source_hash)
        super(bytes)
        @input_assembly, @assembly = input_assembly, transformed
        @original = self
        metadata = IR.freeze_copy({'heap_floor'=>floor, 'abi'=>abi, 'source_hash'=>source_hash})
        @certificate = [input_assembly, transformed, layout, metadata].freeze
        BINDINGS[self] = @certificate
        freeze
      end

      def checked_assembly
        binding = BINDINGS[@original]
        unless binding && @original.frozen? && self == @original &&
            binding[0].equal?(@input_assembly) && binding[1].equal?(@assembly)
          raise IR::Invalid, 'HostCodec emission binding changed'
        end
        @assembly
      end

      def checked_input_assembly
        checked_assembly
        @input_assembly
      end

      def field_layout
        checked_assembly
        BINDINGS[@original][2]
      end

      def checked_metadata
        checked_assembly
        BINDINGS[@original][3]
      end
    end

    # Index only declarations already owned by the Assembly. Assembly's export
    # map includes every declared alias, and import definitions share the same
    # function identity space, so alias checks need no textual index recovery.
    class Index
      attr_reader :assembly, :definitions, :exports
      def initialize(assembly)
        raise IR::Invalid, 'module assembly IR required' unless assembly.instance_of?(IR::Assembly)
        @assembly = assembly
        @definitions = assembly.fields.to_h { |field| [[field.definition.kind, field.definition.id], field] }.freeze
        @exports = assembly.exports.transform_values { |ref| @definitions.fetch([ref.kind, ref.id]) }.freeze
        freeze
      end

      def function(name, required: true)
        field = definitions[[:function, name]]
        raise ArgumentError, "missing allocator/ABI function $#{name}" if required && !field
        field
      end

      def exported_function(name, required: true)
        field = exports[name]
        unless field && field.definition.instance_of?(IR::Function) && !field.definition.import
          raise ArgumentError, "missing allocator export #{name}" if required
          return nil
        end
        field
      end
    end

    module_function

    def apply(wat, opt_in: false)
      return [wat, nil] unless opt_in
      inject(wat)
    end

    def inject(wat)
      input = input_assembly!(wat)
      metadata = describe(input)
      output = Emission.new(input_assembly: input, floor: metadata.fetch('heap_floor'),
        abi: metadata.fetch('abi'), source_hash: metadata.fetch('source_hash'))
      manifest = manifest_for(wat, output, metadata)
      validate_transformed_output!(input_wat: wat, output_wat: output, manifest: manifest)
      [output, manifest]
    end

    def input_assembly!(wat)
      raise ArgumentError, 'HostCodec IR requires an AssemblyEmission' unless wat.instance_of?(IR::AssemblyEmission)
      wat.checked_assembly
    end

    def render(assembly, floor:, abi:, source_hash:)
      transformed = IR::HostEntryAssembly.transform(assembly, floor: floor, abi: abi)
      writer = IR::AssemblyWatWriter.new
      bytes = +"(module\n"
      layout = []
      transformed.fields.each_with_index do |field, index|
        bytes << ";; #{CONTRACT::VERSION} source_hash=#{source_hash}\n" if index == assembly.fields.length
        text = if field.definition.id == 'hce_raw_app_call'
          record = field.value
          params = record.fetch('params').map { |name, type| "(param #{name && "$#{name} "}#{type})" }
          locals = record.fetch('locals').map { |name, type| "(local #{name && "$#{name} "}#{type})" }
          result = "(result #{record.fetch('results').join(' ')})"
          "(func $hce_raw_app_call  #{(params + [result] + locals).join(' ')} #{IR::NativeFoldedRecipeIR::Writer.sequence(record.fetch('body'))})"
        else
          writer.write_field(field)
        end
        layout << [field, bytes.bytesize, text.freeze].freeze
        bytes << text << "\n"
      end
      bytes << ')'
      [bytes, transformed, layout.freeze]
    end

    def output_assembly!(wat)
      raise ArgumentError, 'HostCodec IR requires a structural Host emission' unless wat.instance_of?(Emission)
      wat.checked_assembly
    end

    def describe(assembly)
      index = Index.new(assembly)
      floor = heap_floor!(index)
      data_layout = validate_initial_data_layout!(index, floor)
      abi = parse_abi!(index)
      validate_full_direct_runtime!(index, abi)
      validate_raw_entry!(index)
      abi_source = source_coupling!(index)
      native_hash = Digest::SHA256.hexdigest(abi_source)
      unless native_hash == CONTRACT::SUPPORTED_RUNTIME_SOURCE_SHA256
        raise ArgumentError, "unsupported native/Host.put source version #{native_hash}"
      end
      layout = {'heap_floor'=>floor, 'initial_data_layout'=>data_layout.sort.to_h}
      source_files = %w[host_codec_entry_contract.rb host_codec_native_ir.rb native_ir/host_codec_entry.json host_entry_assembly_ir.rb]
      source_hash = Digest::SHA256.hexdigest([
        CONTRACT::VERSION, CONTRACT::PROFILE_SPEC.sort.to_h.to_json,
        source_files.map { |name| File.binread(File.join(LIB, name)) }.join,
        abi_source, layout.to_json
      ].join("\0"))
      {'heap_floor'=>floor, 'initial_data_layout'=>data_layout, 'abi'=>abi,
        'native_source_hash'=>native_hash, 'source_hash'=>source_hash}
    end

    def global_value!(field, name, mutable:)
      value = field&.definition
      unless value.instance_of?(IR::Global) && value.type == :i32 && value.mutable == mutable
        raise ArgumentError, "#{name} must be #{mutable ? 'mutable' : 'immutable'} i32"
      end
      # AssemblyField supports explicit precomputed definitions. Do not let a
      # mismatching definition certify a different native record's initializer.
      if field.style == :native
        record = field.value
        unless record['kind'] == 'global' && record['id'] == value.id &&
            record['type'] == 'i32' && record['mutable'] == mutable && record['value'] == value.value
          raise ArgumentError, "#{name} structural initializer binding changed"
        end
      elsif field.style != :global || !field.value.equal?(value)
        raise ArgumentError, "#{name} structural global binding changed"
      end
      value.value
    end

    def heap_floor!(index)
      field = index.definitions[[:global, 'heap']]
      if field && field.style == :global && field.options[:anonymous]
        raise ArgumentError, 'initial $heap global must be named'
      end
      floor = global_value!(field, 'initial $heap', mutable: true)
      raise ArgumentError, 'initial heap floor must be positive and leave room for a sentinel' unless floor > 1
      floor
    end

    def parse_abi!(index)
      values = ABI_NAMES.to_h do |name|
        field = index.exports[name]
        value = field && global_value!(field, "ABI global #{name}", mutable: false)
        raise ArgumentError, "unsupported ABI value #{value} for #{name}" if field && ![0, 1].include?(value)
        [name, value]
      end
      {'app_collection'=>values['_app_collection_abi'] == 1,
        'vm_array'=>values['_vm_array_abi'] == 1, 'vm_hash'=>values['_vm_hash_abi'] == 1,
        'vm_string'=>values['_vm_string_abi'] == 1, 'exports'=>values}
    end

    def validate_initial_data_layout!(index, floor)
      segments = 0
      maximum_end = 0
      index.assembly.fields.each do |field|
        next unless field.style == :data
        data = field.value
        raise ArgumentError, 'active data segment structural binding changed' unless data.equal?(field.definition)
        finish = data.address + data.bytes.bytesize
        raise ArgumentError, 'active data segment overlaps initial heap' if finish > floor
        segments += 1
        maximum_end = [maximum_end, finish].max
      end
      {'active_segments'=>segments, 'maximum_end'=>maximum_end}
    end

    def validate_full_direct_runtime!(index, abi)
      expected = {'app_collection'=>false, 'vm_array'=>true, 'vm_hash'=>true, 'vm_string'=>true}
      actual = expected.keys.to_h { |key| [key, abi.fetch(key)] }
      raise ArgumentError, "unsupported host codec ABI #{actual.inspect}; supported profile is full-direct app=false, VM array/hash/string=1" unless actual == expected
      # Source coupling below checks the complete selected runtime records
      # against the existing exact hash. This is stronger than the legacy
      # preliminary substring checks, and also binds every constructor body.
      SOURCE_FUNCTIONS.each { |name| index.function(name) }
      SOURCE_EXPORTS.each { |name| index.exported_function(name) }
      index.function('app_array_new')
      true
    end

    def validate_raw_entry!(index)
      raw = index.exported_function('app_call')
      ensure_private_entry!(index, raw, allowed_exports: ['app_call'])
      record = raw.value
      unless raw.style == :native && record['kind'] == 'function' && record['id'] == raw.definition.id &&
          record['params'] == [['env', 'i64']] && record['results'] == %w[i32 i64 i64] &&
          raw.definition.params == [:i64] && raw.definition.results == [:i32, :i64, :i64]
        raise ArgumentError, 'unsupported app_call signature; expected (param $env i64) (result i32 i64 i64)'
      end
      unless IR::FunctionSemantics.key(raw.definition) == IR::FunctionSemantics.key(raw.build_definition)
        raise ArgumentError, 'raw app_call structural definition binding changed'
      end
      if index.definitions.keys.any? { |_, id| %w[hce_raw_app_call hce_validate_value].include?(id) }
        raise ArgumentError, 'host codec wrapper already installed'
      end
      raw
    end

    def ensure_private_entry!(index, raw, allowed_exports:)
      raise ArgumentError, 'raw entry function is missing' unless raw&.definition.instance_of?(IR::Function)
      names = index.exports.select { |_, field| field.equal?(raw) }.keys
      raise ArgumentError, 'raw entry has an unexpected inline export alias' unless names == allowed_exports
      true
    end

    def source_coupling!(index)
      fields = SOURCE_FUNCTIONS.map { |name| index.function(name) }
      fields.concat(SOURCE_EXPORTS.map { |name| index.exported_function(name) })
      fields << index.function('app_array_new')
      OPTIONAL_FUNCTIONS.each { |name| fields << index.function(name, required: false) }
      ABI_NAMES.each { |name| fields << index.exports[name] }
      writer = IR::AssemblyWatWriter.new
      source = fields.compact.map { |field| writer.write_field(field) }
      host = File.binread(File.expand_path('../host.mjs', LIB))
      first = host.index('  string(bytes) {')
      last = host.index("\n  get(value, depth = 0)", first || 0)
      raise ArgumentError, 'GuestHost input codec source was not recognized' unless first && last
      source << host.lines.grep(/\Aconst MAX_(?:DEPTH|ITEMS|BYTES) =/).join
      source << host.byteslice(first, last - first)
      source.join("\n")
    end

    def manifest_for(input, output, metadata)
      {'version'=>CONTRACT::VERSION, 'enabled'=>true,
        'input_wat_sha256'=>Digest::SHA256.hexdigest(input.b),
        'output_wat_sha256'=>Digest::SHA256.hexdigest(output.b),
        'entry_export'=>'app_call', 'raw_body_private'=>true,
        **metadata, 'deletion_authority'=>false, 'profile'=>CONTRACT::PROFILE_SPEC,
        'proof_limits'=>{
          'one_shot'=>'The first app_call attempt consumes the profile instance before validation; later app_call attempts trap.',
          'tree_check'=>'Object headers are traversed in GuestHost.put postorder and must be strictly storage-ordered and non-overlapping.',
          'freshness_limit'=>'A pointer at or above the initial heap floor with the checked header/layout is not proof of when it was allocated.',
          'object_id_limit'=>'Object IDs must be nonzero; this guard does not claim global uniqueness across heap history.',
          'normal_guest_abi_assumption'=>'The host constructs this input through the standard alloc_input/new_string/new_array/new_hash exports and writes only the ranges returned for those input constructors. The guard does not validate or hash the whole prior heap, snapshots, or method tables.',
          'memory_assumption'=>'No concurrent host or external native mutation of exported linear memory during validation.'},
        'module_assembly_ir'=>output.checked_assembly.summary}
    end

    def validate_manifest!(output, manifest)
      raise ArgumentError, 'host codec manifest must be an in-process Hash' unless manifest.is_a?(Hash)
      expected = {'version'=>CONTRACT::VERSION, 'enabled'=>true, 'deletion_authority'=>false,
        'raw_body_private'=>true, 'profile'=>CONTRACT::PROFILE_SPEC, 'entry_export'=>'app_call'}
      expected.each do |key, value|
        raise ArgumentError, "host codec manifest #{key} mismatch" unless manifest[key] == value
      end
      raise ArgumentError, 'host codec manifest output digest mismatch' unless manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(output.b)
      unless manifest['input_wat_sha256'].is_a?(String) && manifest['input_wat_sha256'].match?(/\A[0-9a-f]{64}\z/)
        raise ArgumentError, 'host codec manifest input digest is malformed'
      end
      true
    end

    def validate_transformed_output!(input_wat:, output_wat:, manifest:)
      input = input_assembly!(input_wat)
      output_assembly!(output_wat)
      unless output_wat.checked_input_assembly.equal?(input)
        raise ArgumentError, 'HostCodec transform input assembly mismatch'
      end
      validate_manifest!(output_wat, manifest)
      unless manifest['input_wat_sha256'] == Digest::SHA256.hexdigest(input_wat.b)
        raise ArgumentError, 'host codec manifest input digest mismatch'
      end
      validate_final_output!(output_wat: output_wat, manifest: manifest)
    end

    def validate_final_output!(output_wat:, manifest:)
      output = output_assembly!(output_wat)
      validate_manifest!(output_wat, manifest)
      input = output_wat.checked_input_assembly
      metadata = describe(input)
      metadata.each do |key, value|
        raise ArgumentError, "host codec manifest #{key} mismatch" unless manifest[key] == value
      end
      unless output_wat.checked_metadata == metadata.slice('heap_floor', 'abi', 'source_hash')
        raise ArgumentError, 'transformed module source marker binding mismatch'
      end
      validate_structure!(input, output, metadata)
      unless manifest['module_assembly_ir'] == output.summary
        raise ArgumentError, 'host codec manifest module assembly mismatch'
      end
      true
    rescue KeyError, TypeError, NoMethodError => error
      raise ArgumentError, "invalid HostCodec final output manifest: #{error.class}"
    end

    def validate_structure!(input, output, metadata)
      index = Index.new(input)
      raw = validate_raw_entry!(index)
      abi = metadata.fetch('abi')
      bits = (abi.fetch('app_collection') ? 4 : 0) | (abi.fetch('vm_array') ? 2 : 0) | (abi.fetch('vm_hash') ? 1 : 0)
      expected_helpers = HostCodecNativeIR::TEMPLATES.fetch(bits.to_s).bind(
        constants: {heap_floor: metadata.fetch('heap_floor')}).bound_fields
      unless output.fields.length == input.fields.length + expected_helpers.length
        raise ArgumentError, 'transformed module field count mismatch'
      end
      input.fields.each_with_index do |field, position|
        transformed = output.fields.fetch(position)
        valid = if field.equal?(raw)
          transformed.style == :native && transformed.value == field.value.merge('id'=>'hce_raw_app_call', 'exports'=>[])
        else
          transformed.equal?(field)
        end
        raise ArgumentError, 'transformed module fields do not match validated HostCodec transformation' unless valid
      end
      output.fields.drop(input.fields.length).zip(expected_helpers).each do |field, expected|
        unless field.style == :native && field.value == expected
          raise ArgumentError, 'HostCodec helper form is missing or changed'
        end
      end
      output_index = Index.new(output)
      ensure_private_entry!(output_index, output_index.function('hce_raw_app_call'), allowed_exports: [])
      gate = output_index.exported_function('app_call')
      unless output.fields.drop(input.fields.length).any? { |field| field.equal?(gate) }
        raise ArgumentError, 'exported app_call is not the HostCodec gate'
      end
      true
    end
  end
end
