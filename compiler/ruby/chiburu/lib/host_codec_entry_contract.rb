# frozen_string_literal: true

require 'digest'
require 'json'

module ChiburuPrototype
  # Adds an explicit, opt-in WebAssembly boundary for the shape that
  # GuestHost#put creates from a JSON-like JavaScript value. This module is
  # opt-in: generators may attach their structural Assembly to WAT bytes,
  # but callers still enable this boundary with apply(..., opt_in: true).
  module HostCodecEntryContract
    VERSION = 'host-codec-json-entry-v1'
    MAX_DEPTH = 32
    MAX_ITEMS = 4096
    MAX_BYTES = 1 << 20
    MAX_ARRAY_CAPACITY = 131_000
    MAX_HASH_CAPACITY = 65_000
    # This pin covers the supported allocator/object-constructor runtime forms
    # and the GuestHost codec source. Per-module heap floors and active data
    # layouts are deliberately excluded: those are derived and bound in each
    # emitted-module manifest/source hash below.
    SUPPORTED_RUNTIME_SOURCE_SHA256 = '2f87e89907c37fdd9b663ac26f0634f6963474d3e7e9b0660f6749d2ddda121b'

    PROFILE_SPEC = {
      'version' => VERSION,
      'root' => 'Hash kind 3 only; own PATH_INFO presence is not required',
      'values' => ['null', 'false', 'true', 'int61', 'String kind 1', 'Array kind 2', 'Hash kind 3'].freeze,
      'hash_keys' => 'String kind 1 only',
      'hash_default' => 'nil',
      'hash_default_proc' => 'nil',
      'string_encoding' => 'VM flags offset 4 equal zero (default UTF-8); invalid byte sequences remain byte strings',
      'string_reserved_word' => 'offset 44 equal zero, matching freshly allocated host strings in zeroed heap memory',
      'max_depth' => MAX_DEPTH,
      'max_items_per_array_or_hash' => MAX_ITEMS,
      'max_string_bytes_per_string' => MAX_BYTES,
      'invalid_utf8' => 'accepted as bytes; no decode is performed',
      'object_storage' => 'host-put allocation order; non-overlapping checked storage',
      'object_identity' => 'pointer reuse rejected within the input traversal; no global object-ID claim',
      'freshness' => 'only address-at-or-above-emitted-heap-floor and exact checked shape are established',
      'normal_guest_abi_assumption' => 'Host uses alloc_input/new_string/new_array/new_hash and writes only constructor-returned input ranges; no direct snapshot, method-table, or private-heap mutation',
      'one_call' => 'profile app_call is one-shot, including validation failures',
      'body' => 'private raw body called only after validation',
      'callbacks_during_validation' => false,
      'deletion_authority' => false
    }.freeze

    # NativeRuntimeEdgeAudit binds these exact loaded functions when it issues
    # a source-bound Result for a transformed compiler emission. Keep the list
    # explicit so a new helper cannot silently become part of the transform.
    TRANSFORMATION_METHOD_NAMES = %i[
      apply compact direct_children direct_string_literals exported_form
      exported_function! form_at form_head function_form_by_name heap_floor!
      helper_wat inject module_child_forms! module_form_parts! parse_abi!
      require_fragments! skip_block_comment skip_ignorable skip_string
      source_coupling! validate_full_direct_runtime!
      ensure_no_raw_entry_export_aliases!
      validate_final_output! validate_initial_data_layout! validate_transformed_output!
      wat_string_byte_length
    ].freeze

    module_function

    # The default path is a byte-for-byte no-op. Integration must be explicit.
    def apply(wat, opt_in: false)
      return [wat, nil] unless opt_in

      inject(wat)
    end

    # Returns [profiled_wat, manifest]. The sole app_call export becomes the
    # validating gate; the original function body is renamed to a private WAT
    # function, so there is no raw exported bypass in profile builds.
    def inject(wat)
      raise ArgumentError, 'WAT must be a String' unless wat.is_a?(String)
      assembly = if defined?(ModuleIR::AssemblyEmission) && wat.instance_of?(ModuleIR::AssemblyEmission)
        wat.checked_assembly
      end
      wat = wat.b

      forms, _module_start, module_close = module_form_parts!(wat)
      floor = heap_floor!(forms)
      data_layout = validate_initial_data_layout!(forms, floor)
      abi = parse_abi!(forms)
      validate_full_direct_runtime!(forms, abi)
      raise ArgumentError, 'module start functions are unsupported by host codec profile' if forms.any? { |form| form_head(form) == 'start' }
      module_exports = forms.select { |form| form_head(form) == 'export' }
      if module_exports.any? { |form| form.match?(/\A\(export\s+"app_call"(?:\s|\))/) }
        raise ArgumentError, 'module-level app_call exports are unsupported; expected one inline function export'
      end
      raw_form, raw_start, raw_finish = exported_function!(forms, wat, 'app_call')
      ensure_no_raw_entry_export_aliases!(forms, raw_form: raw_form, inline_export_policy: :app_call)
      raise ArgumentError, 'host codec wrapper already installed' if wat.include?('$hce_raw_app_call') || wat.include?('$hce_validate_value')
      raw_children = direct_children(raw_form)
      unless raw_children.include?('(param $env i64)') && raw_children.include?('(result i32 i64 i64)')
        raise ArgumentError, 'unsupported app_call signature; expected (param $env i64) (result i32 i64 i64)'
      end

      abi_source = source_coupling!(forms)
      native_source_hash = Digest::SHA256.hexdigest(abi_source)
      if native_source_hash != SUPPORTED_RUNTIME_SOURCE_SHA256
        raise ArgumentError, "unsupported native/Host.put source version #{native_source_hash}"
      end
      emission_layout = {
        'heap_floor' => floor,
        'initial_data_layout' => data_layout.sort.to_h
      }
      source_hash = Digest::SHA256.hexdigest([
        VERSION,
        PROFILE_SPEC.sort.to_h.to_json,
        File.binread(__FILE__) + File.binread(File.join(__dir__,'host_codec_native_ir.rb')) + File.binread(File.join(__dir__,'native_ir/host_codec_entry.json')) + File.binread(File.join(__dir__,'host_entry_assembly_ir.rb')),
        abi_source,
        emission_layout.to_json
      ].join("\0"))

      if assembly
        result, transformed_assembly = ModuleIR::HostEntryAssembly.write(assembly, floor: floor, abi: abi, source_hash: source_hash)
      else
        raw_private = raw_form
          .sub(/\A\(func(?:\s+\$[^\s()]+)?/, '(func $hce_raw_app_call')
          .sub(/\(export\s+"app_call"\)/, '')
        raise ArgumentError, 'could not privatize app_call body' if raw_private == raw_form || raw_private.include?('(export "app_call")')
  
        helper = helper_wat(floor: floor, abi: abi, source_hash: source_hash)
        result = wat.dup
        result[raw_start...raw_finish] = raw_private
        shifted_module_close = module_close + raw_private.bytesize - raw_form.bytesize
        result.insert(shifted_module_close, "\n;; #{VERSION} source_hash=#{source_hash}\n#{helper}\n")
      end
      manifest = {
        'version' => VERSION,
        'enabled' => true,
        'input_wat_sha256' => Digest::SHA256.hexdigest(wat.b),
        'output_wat_sha256' => Digest::SHA256.hexdigest(result.b),
        'entry_export' => 'app_call',
        'raw_body_private' => true,
        'heap_floor' => floor,
        'initial_data_layout' => data_layout,
        'abi' => abi,
        'native_source_hash' => native_source_hash,
        'source_hash' => source_hash,
        'deletion_authority' => false,
        'profile' => PROFILE_SPEC,
        'proof_limits' => {
          'one_shot' => 'The first app_call attempt consumes the profile instance before validation; later app_call attempts trap.',
          'tree_check' => 'Object headers are traversed in GuestHost.put postorder and must be strictly storage-ordered and non-overlapping.',
          'freshness_limit' => 'A pointer at or above the initial heap floor with the checked header/layout is not proof of when it was allocated.',
          'object_id_limit' => 'Object IDs must be nonzero; this guard does not claim global uniqueness across heap history.',
          'normal_guest_abi_assumption' => 'The host constructs this input through the standard alloc_input/new_string/new_array/new_hash exports and writes only the ranges returned for those input constructors. The guard does not validate or hash the whole prior heap, snapshots, or method tables.',
          'memory_assumption' => 'No concurrent host or external native mutation of exported linear memory during validation.'
        }
      }
      manifest['module_assembly_ir'] = transformed_assembly.summary if assembly
      validate_transformed_output!(input_wat: wat, output_wat: result, manifest: manifest)
      [result, manifest]
    end

    # Independently checks the compiler emission transform. The output's
    # top-level module forms must be exactly the original forms with app_call
    # privatized plus the helper forms generated from the validated profile.
    # This is validation of a transformation result, not an evidence issuer.
    def validate_transformed_output!(input_wat:, output_wat:, manifest:)
      raise ArgumentError, 'host codec input WAT must be a String' unless input_wat.is_a?(String)
      raise ArgumentError, 'host codec output WAT must be a String' unless output_wat.is_a?(String)
      raise ArgumentError, 'host codec manifest must be an in-process Hash' unless manifest.is_a?(Hash)
      input_wat = input_wat.b
      output_wat = output_wat.b

      raise ArgumentError, 'host codec manifest version mismatch' unless manifest['version'] == VERSION
      raise ArgumentError, 'host codec transform is not enabled' unless manifest['enabled'] == true
      raise ArgumentError, 'host codec manifest grants deletion authority' unless manifest['deletion_authority'] == false
      raise ArgumentError, 'host codec manifest does not keep the raw body private' unless manifest['raw_body_private'] == true
      raise ArgumentError, 'host codec manifest profile mismatch' unless manifest['profile'] == PROFILE_SPEC
      raise ArgumentError, 'host codec manifest input digest mismatch' unless
        manifest['input_wat_sha256'] == Digest::SHA256.hexdigest(input_wat)
      raise ArgumentError, 'host codec manifest output digest mismatch' unless
        manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(output_wat)

      input_forms, = module_form_parts!(input_wat)
      output_forms, = module_form_parts!(output_wat)
      floor = heap_floor!(input_forms)
      data_layout = validate_initial_data_layout!(input_forms, floor)
      abi = parse_abi!(input_forms)
      validate_full_direct_runtime!(input_forms, abi)
      abi_source = source_coupling!(input_forms)
      native_source_hash = Digest::SHA256.hexdigest(abi_source)
      raise ArgumentError, 'unsupported native/Host.put source in transformed emission' unless
        native_source_hash == SUPPORTED_RUNTIME_SOURCE_SHA256
      emission_layout = {
        'heap_floor' => floor,
        'initial_data_layout' => data_layout.sort.to_h
      }
      source_hash = Digest::SHA256.hexdigest([
        VERSION,
        PROFILE_SPEC.sort.to_h.to_json,
        File.binread(__FILE__) + File.binread(File.join(__dir__,'host_codec_native_ir.rb')) + File.binread(File.join(__dir__,'native_ir/host_codec_entry.json')) + File.binread(File.join(__dir__,'host_entry_assembly_ir.rb')),
        abi_source,
        emission_layout.to_json
      ].join("\0"))
      raise ArgumentError, 'host codec manifest heap floor mismatch' unless manifest['heap_floor'] == floor
      raise ArgumentError, 'host codec manifest initial data layout mismatch' unless manifest['initial_data_layout'] == data_layout
      raise ArgumentError, 'host codec manifest ABI mismatch' unless manifest['abi'] == abi
      raise ArgumentError, 'host codec manifest native source mismatch' unless manifest['native_source_hash'] == native_source_hash
      raise ArgumentError, 'host codec manifest source hash mismatch' unless manifest['source_hash'] == source_hash
      raise ArgumentError, 'host codec manifest export mismatch' unless manifest['entry_export'] == 'app_call'

      raw_form, = exported_function!(input_forms, input_wat, 'app_call')
      ensure_no_raw_entry_export_aliases!(input_forms, raw_form: raw_form, inline_export_policy: :app_call)
      expected_raw_private = raw_form
        .sub(/\A\(func(?:\s+\$[^\s()]+)?/, '(func $hce_raw_app_call')
        .sub(/\(export\s+"app_call"\)/, '')
      raise ArgumentError, 'could not independently derive private raw app_call' if
        expected_raw_private == raw_form || expected_raw_private.include?('(export "app_call")')
      expected_forms = input_forms.dup
      raw_index = expected_forms.index(raw_form)
      raise ArgumentError, 'raw app_call form disappeared from input module' unless raw_index
      expected_forms[raw_index] = expected_raw_private
      helper = helper_wat(floor: floor, abi: abi, source_hash: source_hash)
      expected_forms.concat(module_child_forms!("(module #{helper})"))
      raise ArgumentError, 'transformed module forms do not match the validated HostCodec transformation' unless
        output_forms == expected_forms
      raw_output = function_form_by_name(output_forms, 'hce_raw_app_call')
      ensure_no_raw_entry_export_aliases!(output_forms, raw_form: raw_output, inline_export_policy: :none)
      marker = ";; #{VERSION} source_hash=#{source_hash}"
      raise ArgumentError, 'transformed module source marker mismatch' unless output_wat.include?(marker)
      true
    end

    # Checks a frozen compiler Result without retaining another full copy of
    # its raw input WAT. The issuance path has already compared every output
    # top-level form to that input; this recheck binds the exact final bytes to
    # the manifest and verifies the private entry/helper shape again.
    def validate_final_output!(output_wat:, manifest:)
      raise ArgumentError, 'host codec output WAT must be a String' unless output_wat.is_a?(String)
      raise ArgumentError, 'host codec manifest must be an in-process Hash' unless manifest.is_a?(Hash)
      output_wat = output_wat.b
      raise ArgumentError, 'host codec manifest version mismatch' unless manifest['version'] == VERSION
      raise ArgumentError, 'host codec transform is not enabled' unless manifest['enabled'] == true
      raise ArgumentError, 'host codec manifest grants deletion authority' unless manifest['deletion_authority'] == false
      raise ArgumentError, 'host codec manifest does not keep the raw body private' unless manifest['raw_body_private'] == true
      raise ArgumentError, 'host codec manifest profile mismatch' unless manifest['profile'] == PROFILE_SPEC
      raise ArgumentError, 'host codec manifest output digest mismatch' unless
        manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(output_wat)
      raise ArgumentError, 'host codec manifest input digest is malformed' unless
        manifest['input_wat_sha256'].is_a?(String) && manifest['input_wat_sha256'].match?(/\A[0-9a-f]{64}\z/)

      forms, = module_form_parts!(output_wat)
      raise ArgumentError, 'host codec manifest export mismatch' unless manifest['entry_export'] == 'app_call'
      raise ArgumentError, 'module-level app_call export is unsupported' if forms.any? do |form|
        form_head(form) == 'export' && form.match?(/\A\(export\s+"app_call"(?:\s|\))/)
      end
      app_call, = exported_function!(forms, output_wat, 'app_call')
      raw = function_form_by_name(forms, 'hce_raw_app_call')
      ensure_no_raw_entry_export_aliases!(forms, raw_form: raw, inline_export_policy: :none)

      floor = manifest.fetch('heap_floor')
      abi = manifest.fetch('abi')
      source_hash = manifest.fetch('source_hash')
      helper = helper_wat(floor: floor, abi: abi, source_hash: source_hash)
      expected_forms = module_child_forms!("(module #{helper})")
      actual_helper_forms = expected_forms.select do |form|
        %w[func global].include?(form_head(form)) && form.match?(/\$hce_/)
      end
      raise ArgumentError, 'HostCodec helper set is incomplete' if actual_helper_forms.empty?
      actual_helper_forms.each do |expected|
        raise ArgumentError, 'HostCodec helper form is missing or duplicated' unless forms.count(expected) == 1
      end
      expected_app = actual_helper_forms.find { |form| form == app_call }
      raise ArgumentError, 'exported app_call is not the HostCodec gate' unless expected_app
      marker = ";; #{VERSION} source_hash=#{source_hash}"
      raise ArgumentError, 'transformed module source marker mismatch' unless output_wat.include?(marker)
      true
    rescue KeyError, TypeError, NoMethodError => error
      raise ArgumentError, "invalid HostCodec final output manifest: #{error.class}"
    end

    def heap_floor!(forms)
      globals = forms.select { |form| form.match?(/\A\(global\s+\$heap(?:\s|\()/) }
      raise ArgumentError, "expected one initial $heap global, found #{globals.length}" unless globals.length == 1
      children = direct_children(globals.first)
      raise ArgumentError, 'initial $heap global is not mutable i32' unless children.include?('(mut i32)')
      value = children.filter_map { |child| child.match(/\A\(i32\.const\s+(\d+)\)\z/)&.captures&.first }
      raise ArgumentError, 'initial $heap must be a literal i32 constant' unless value.length == 1

      floor = Integer(value.first, 10)
      raise ArgumentError, 'initial heap floor must be positive and leave room for a sentinel' unless floor > 1
      floor
    end

    def parse_abi!(forms)
      names = %w[_app_collection_abi _vm_array_abi _vm_hash_abi _vm_string_abi]
      values = names.to_h do |name|
        globals = forms.select { |form| form_head(form) == 'global' && direct_children(form).include?(%((export "#{name}"))) }
        raise ArgumentError, "multiple ABI globals #{name}" if globals.length > 1
        next [name, nil] if globals.empty?

        children = direct_children(globals.first)
        raise ArgumentError, "ABI global #{name} must be immutable i32" if children.include?('(mut i32)')
        constants = children.filter_map { |child| child.match(/\A\(i32\.const\s+(\d+)\)\z/)&.captures&.first }
        raise ArgumentError, "ABI global #{name} is not an i32 constant" unless constants.length == 1
        value = Integer(constants.first, 10)
        raise ArgumentError, "unsupported ABI value #{value} for #{name}" unless [0, 1].include?(value)
        [name, value]
      end
      {
        'app_collection' => values['_app_collection_abi'] == 1,
        'vm_array' => values['_vm_array_abi'] == 1,
        'vm_hash' => values['_vm_hash_abi'] == 1,
        'vm_string' => values['_vm_string_abi'] == 1,
        'exports' => values
      }
    end

    # WebAssembly initializes memory to zero, except for active data segments.
    # The full-direct profile relies on the word after the inline String data
    # pointer remaining zero because string_copy does not write that reserved
    # word. Fail closed if any emitted data segment reaches the initial heap.
    def validate_initial_data_layout!(forms, floor)
      segments = 0
      maximum_end = 0
      forms.each do |form|
        next unless form_head(form) == 'data'

        offsets = direct_children(form).filter_map do |child|
          next unless form_head(child) == 'i32.const'
          child.match(/\A\(i32\.const\s+(\d+)\)\z/)&.captures&.first
        end
        next if offsets.empty? # Passive segments do not initialize memory.
        raise ArgumentError, 'unsupported active data segment address form' unless offsets.length == 1
        raise ArgumentError, 'unsupported active data segment memory selector' if direct_children(form).any? { |child| form_head(child) == 'memory' }

        strings = direct_string_literals(form)
        raise ArgumentError, 'active data segment has no literal bytes' if strings.empty?
        start = Integer(offsets.first, 10)
        finish = start + strings.sum { |bytes| wat_string_byte_length(bytes) }
        raise ArgumentError, 'active data segment overlaps initial heap' if finish > floor
        segments += 1
        maximum_end = [maximum_end, finish].max
      end
      { 'active_segments' => segments, 'maximum_end' => maximum_end }
    end

    def direct_string_literals(form)
      strings = []
      i = 1
      while i < form.bytesize - 1
        i = skip_ignorable(form, i)
        break if i >= form.bytesize - 1
        if form.getbyte(i) == 34
          finish = skip_string(form, i)
          strings << form.byteslice(i + 1, finish - i - 2)
          i = finish
        elsif form.getbyte(i) == 40
          child = form_at(form, i)
          i += child.bytesize
        else
          i += 1 while i < form.bytesize && ![9, 10, 13, 32, 40, 41].include?(form.getbyte(i))
        end
      end
      strings
    end

    def wat_string_byte_length(raw)
      i = 0
      length = 0
      while i < raw.bytesize
        if raw.getbyte(i) != 92
          length += 1
          i += 1
          next
        end
        i += 1
        raise ArgumentError, 'truncated WAT data string escape' if i >= raw.bytesize
        if i + 1 < raw.bytesize && raw.byteslice(i, 2).match?(/\A[0-9a-fA-F]{2}\z/)
          length += 1
          i += 2
        elsif raw.getbyte(i) == 117 && raw.getbyte(i + 1) == 123
          close = raw.index('}'.b, i + 2)
          raise ArgumentError, 'unterminated WAT Unicode escape' unless close
          codepoints = raw.byteslice(i + 2, close - i - 2).split(/[\t\n\r ]+/).reject(&:empty?)
          raise ArgumentError, 'empty WAT Unicode escape' if codepoints.empty?
          codepoints.each do |hex|
            cp = Integer(hex, 16)
            raise ArgumentError, 'invalid WAT Unicode scalar' if cp > 0x10ffff || (0xd800..0xdfff).cover?(cp)
            length += cp <= 0x7f ? 1 : (cp <= 0x7ff ? 2 : (cp <= 0xffff ? 3 : 4))
          end
          i = close + 1
        else
          length += 1
          i += 1
        end
      end
      length
    end

    def exported_function!(forms, wat, export_name)
      marker = %((export "#{export_name}"))
      candidates = forms.select do |form|
        form_head(form) == 'func' && form.include?(marker) && direct_children(form).include?(marker)
      end
      raise ArgumentError, "expected one exported function #{export_name}, found #{candidates.length}" unless candidates.length == 1
      form = candidates.first
      start = wat.index(form)
      raise ArgumentError, "cannot locate function bytes for export #{export_name}" unless start
      [form, start, start + form.bytesize]
    end

    def form_at(source, start)
      raise ArgumentError, 'form does not start at an opening parenthesis' unless source.getbyte(start) == 40

      depth = 0
      in_string = false
      escaped = false
      line_comment = false
      block_comment = 0
      i = start
      while i < source.bytesize
        ch = source.getbyte(i)
        nxt = source.getbyte(i + 1)
        if line_comment
          line_comment = false if ch == 10
        elsif block_comment.positive?
          if ch == 40 && nxt == 59
            block_comment += 1
            i += 1
          elsif ch == 59 && nxt == 41
            block_comment -= 1
            i += 1
          end
        elsif in_string
          if escaped
            escaped = false
          elsif ch == 92
            escaped = true
          elsif ch == 34
            in_string = false
          end
        elsif ch == 34
          in_string = true
        elsif ch == 59 && nxt == 59
          line_comment = true
          i += 1
        elsif ch == 40 && nxt == 59
          block_comment = 1
          i += 1
        elsif ch == 40
          depth += 1
        elsif ch == 41
          depth -= 1
          return source.byteslice(start, i - start + 1) if depth.zero?
        end
        i += 1
      end
      raise ArgumentError, 'unterminated WAT form'
    end

    def form_head(form)
      form.match(/\A\(\s*([^\s()]+)/)&.captures&.first
    end

    def direct_children(form)
      children = []
      i = 1
      while i < form.bytesize - 1
        i = skip_ignorable(form, i)
        break if i >= form.bytesize - 1

        ch = form.getbyte(i)
        if ch == 40
          child = form_at(form, i)
          children << child
          i += child.bytesize
        elsif ch == 34
          i = skip_string(form, i)
        else
          i += 1 while i < form.bytesize && ![9, 10, 13, 32, 40, 41].include?(form.getbyte(i))
        end
      end
      children
    end

    def skip_ignorable(source, start)
      i = start
      loop do
        i += 1 while i < source.bytesize && [9, 10, 13, 32].include?(source.getbyte(i))
        if source.getbyte(i) == 59 && source.getbyte(i + 1) == 59
          newline = source.index("\n".b, i + 2)
          i = newline ? newline + 1 : source.bytesize
        elsif source.getbyte(i) == 40 && source.getbyte(i + 1) == 59
          i = skip_block_comment(source, i)
        else
          return i
        end
      end
    end

    def skip_block_comment(source, start)
      depth = 1
      i = start + 2
      while i < source.bytesize && depth.positive?
        if source.getbyte(i) == 40 && source.getbyte(i + 1) == 59
          depth += 1
          i += 2
        elsif source.getbyte(i) == 59 && source.getbyte(i + 1) == 41
          depth -= 1
          i += 2
        else
          i += 1
        end
      end
      raise ArgumentError, 'unterminated WAT block comment' unless depth.zero?
      i
    end

    def skip_string(source, start)
      i = start + 1
      escaped = false
      while i < source.bytesize
        ch = source.getbyte(i)
        if escaped
          escaped = false
        elsif ch == 92
          escaped = true
        elsif ch == 34
          return i + 1
        end
        i += 1
      end
      raise ArgumentError, 'unterminated WAT string'
    end

    def module_child_forms!(wat)
      module_form_parts!(wat).first
    end

    def module_form_parts!(wat)
      start = skip_ignorable(wat, 0)
      raise ArgumentError, 'expected a WAT module form' unless wat.byteslice(start, 7) == '(module'.b
      module_form = form_at(wat, start)
      raise ArgumentError, 'module form has unexpected head' unless form_head(module_form) == 'module'
      finish = start + module_form.bytesize
      trailing = skip_ignorable(wat, finish)
      raise ArgumentError, 'unexpected text after WAT module' unless trailing == wat.bytesize
      [direct_children(module_form), start, finish - 1]
    end

    def function_form_by_name(forms, name, required: true)
      candidates = forms.select do |form|
        form_head(form) == 'func' && form.match?(/\A\(func\s+\$#{Regexp.escape(name)}(?:\s|\()/)
      end
      raise ArgumentError, "multiple functions named $#{name}" if candidates.length > 1
      if candidates.empty?
        raise ArgumentError, "missing allocator/ABI function $#{name}" if required
        return nil
      end
      candidates.first
    end

    # Fail closed if the source entry has more than its expected inline export,
    # or if any module export names the raw function by identifier or index.
    # Function indices count imported functions first, followed by definitions
    # in module order, as required by the WebAssembly index space.
    def ensure_no_raw_entry_export_aliases!(forms, raw_form:, inline_export_policy:)
      raise ArgumentError, 'raw entry function is missing' unless raw_form && form_head(raw_form) == 'func'

      inline_exports = direct_children(raw_form).select { |child| form_head(child) == 'export' }
      allowed_inline = case inline_export_policy
      when :app_call then ['(export "app_call")']
      when :none then []
      else raise ArgumentError, 'unsupported raw-entry inline export policy'
      end
      raise ArgumentError, 'raw entry has an unexpected inline export alias' unless inline_exports == allowed_inline

      raw_index = forms.select { |form| form_head(form) == 'import' }.sum do |form|
        direct_children(form).count { |child| form_head(child) == 'func' }
      end
      raw_position = forms.index { |form| form.equal?(raw_form) }
      raise ArgumentError, 'raw entry function is absent from module order' unless raw_position
      raw_index += forms.take(raw_position).count { |form| form_head(form) == 'func' }
      raw_name = raw_form.match(/\A\(\s*func\s+(\$[^\s()]+)/)&.captures&.first

      forms.each do |form|
        next unless form_head(form) == 'export'

        descriptors = direct_children(form).select { |child| form_head(child) == 'func' }
        raise ArgumentError, 'module-level export has multiple function descriptors' if descriptors.length > 1
        next if descriptors.empty?

        target_match = descriptors.first.match(/\A\(\s*func\s+(\$[^\s()]+|\d+)\s*\)\z/)
        raise ArgumentError, 'unsupported module-level function export target' unless target_match
        target = target_match.captures.first
        if (raw_name && target == raw_name) || (target.match?(/\A\d+\z/) && Integer(target, 10) == raw_index)
          raise ArgumentError, 'module-level export aliases the raw entry function'
        end
      end
      true
    end

    def exported_form(forms, name, required: true)
      marker = %((export "#{name}"))
      candidates = forms.select do |form|
        form_head(form) == 'func' && form.include?(marker) && direct_children(form).include?(marker)
      end
      if candidates.empty?
        raise ArgumentError, "missing allocator export #{name}" if required
        return nil
      end
      raise ArgumentError, "multiple allocator exports #{name}" if candidates.length > 1
      candidates.first
    end

    def validate_full_direct_runtime!(forms, abi)
      expected = {
        'app_collection' => false,
        'vm_array' => true,
        'vm_hash' => true,
        'vm_string' => true
      }
      actual = expected.keys.to_h { |key| [key, abi.fetch(key)] }
      raise ArgumentError, "unsupported host codec ABI #{actual.inspect}; supported profile is full-direct app=false, VM array/hash/string=1" unless actual == expected

      alloc = compact(function_form_by_name(forms, 'alloc'))
      init = compact(function_form_by_name(forms, 'init_header'))
      string_copy = compact(function_form_by_name(forms, 'string_copy'))
      new_string = compact(exported_form(forms, 'new_string'))
      new_array = compact(exported_form(forms, 'new_array'))
      new_hash = compact(exported_form(forms, 'new_hash'))
      app_array_new = compact(function_form_by_name(forms, 'app_array_new'))

      require_fragments!('allocator $alloc', alloc, ['(global.get$heap)', 'global.set$heap', '(memory.grow'])
      require_fragments!('header initializer $init_header', init, ['(i32.storeoffset=8(local.get$p)(i32.const0))', '(i32.storeoffset=24(local.get$p)(i32.const0))', '(i32.storeoffset=28(local.get$p)(i32.const1))', '(i64.storeoffset=16(local.get$p)(local.get$id))'])
      require_fragments!('string allocator $string_copy', string_copy, [
        '(call$alloc(i32.add(i32.const48)(local.get$length)))',
        '(call$init_header(local.get$p)(i32.const1)(i32.add(i32.const16)(local.get$length)))',
        '(i32.storeoffset=32(local.get$p)(local.get$length))',
        '(i32.storeoffset=36(local.get$p)(local.get$length))',
        '(i32.storeoffset=40(local.get$p)(i32.const0))',
        '(memory.copy(i32.add(local.get$p)(i32.const48))'
      ])
      require_fragments!('export new_string', new_string, ['(call$string_copy(local.get0)(local.get1))'])
      require_fragments!('array allocator $app_array_new', app_array_new, [
        '(call$alloc(i32.const48))',
        '(call$init_header(local.get$p)(i32.const2)(i32.const16))',
        '(i32.storeoffset=40(local.get$p)(i32.const0))'
      ])
      require_fragments!('export new_array', new_array, [
        '(call$app_array_new(local.get$n))',
        '(i32.storeoffset=32(i32.wrap_i64(local.get$v))(local.get$n))'
      ])
      require_fragments!('export new_hash', new_hash, [
        '(call$alloc(i32.const72))',
        '(call$init_header(local.get$p)(i32.const3)(i32.const40))',
        '(i32.storeoffset=32(local.get$p)(local.get$n))',
        '(i32.storeoffset=36(local.get$p)(local.get$n))',
        '(i32.storeoffset=40(local.get$p)(local.get$data))',
        '(memory.fill(i32.add(local.get$p)(i32.const32))(i32.const0)(i32.const40))'
      ])
      require_fragments!('export alloc_input', compact(exported_form(forms, 'alloc_input')), ['(call$alloc(local.get0))'])
    end

    def compact(form)
      form.gsub(/\s+/, '')
    end

    def require_fragments!(name, text, fragments)
      missing = fragments.reject { |fragment| text.include?(fragment) }
      raise ArgumentError, "unsupported #{name} source; missing #{missing.join(', ')}" unless missing.empty?
    end

    def source_coupling!(forms)
      source_forms = [
        function_form_by_name(forms, 'alloc'),
        function_form_by_name(forms, 'init_header'),
        function_form_by_name(forms, 'string_copy'),
        exported_form(forms, 'alloc_input'),
        exported_form(forms, 'new_string'),
        exported_form(forms, 'new_array'),
        exported_form(forms, 'new_hash'),
        function_form_by_name(forms, 'app_array_new')
      ]
      %w[app_collection_ptr app_hash_new vm_array_data vm_hash_data vm_string_data_p].each do |name|
        form = function_form_by_name(forms, name, required: false)
        source_forms << form if form
      end
      %w[_app_collection_abi _vm_array_abi _vm_hash_abi _vm_string_abi].each do |name|
        marker = %((export "#{name}"))
        form = forms.find { |item| form_head(item) == 'global' && direct_children(item).include?(marker) }
        source_forms << form if form
      end
      host_source = File.binread(File.expand_path('../host.mjs', __dir__))
      host_start = host_source.index("  string(bytes) {")
      host_finish = host_source.index("\n  get(value, depth = 0)", host_start || 0)
      raise ArgumentError, 'GuestHost input codec source was not recognized' unless host_start && host_finish
      source_forms << host_source.lines.grep(/\Aconst MAX_(?:DEPTH|ITEMS|BYTES) =/).join
      source_forms << host_source.byteslice(host_start, host_finish - host_start)
      source_forms.join("\n")
    end

    def helper_wat(floor:, abi:, source_hash:)
      require_relative 'host_codec_native_ir'
      HostCodecNativeIR.write(floor:floor,abi:abi)









































































































































































    end
  end
end
