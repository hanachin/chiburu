# frozen_string_literal: true
require 'digest'
require_relative 'module_assembly_ir'
require_relative 'host_codec_entry_contract'
require_relative 'host_codec_native_ir'

module ChiburuPrototype
  module ModuleIR
    # Structural Host entry transform. The source-owned HostCodec contract
    # derives its metadata and independently validates every output form.
    module HostEntryAssembly
      Result = Struct.new(:assembly, :wat, :manifest, keyword_init: true)
      module_function

      def transform(assembly, floor:, abi:)
        raise Invalid, 'module assembly IR required' unless assembly.instance_of?(Assembly)
        raise Invalid, 'nonnegative heap floor required' unless floor.is_a?(Integer) && floor >= 0
        HostCodecNativeIR::DOCUMENT.fetch('limits').each do |name, value|
          raise Invalid, "Host codec limit changed: #{name}" unless HostCodecEntryContract.const_get(name) == value
        end
        keys = %w[app_collection vm_array vm_hash]
        raise Invalid, 'boolean Host ABI flags required' unless abi.is_a?(Hash) && keys.all? { |key| [true, false].include?(abi[key]) }
        entry = assembly.exports.fetch('app_call') { raise Invalid, 'missing app_call export' }
        field = assembly.fields.find { |candidate| candidate.definition.kind == entry.kind && candidate.definition.id == entry.id }
        unless field.style == :native && field.value['kind'] == 'function' && field.value.fetch('exports', []) == ['app_call']
          raise Invalid, 'single native app_call export required'
        end
        function = field.definition
        unless function.params == [:i64] && function.results == [:i32, :i64, :i64]
          raise Invalid, 'unsupported app_call signature'
        end
        # Renaming is safe only when no module instruction refers to the raw
        # entry. A call/reference requires a separate, explicit rewrite policy.
        assembly.definitions.grep(Function).each do |item|
          item.each_instruction do |instruction|
            if instruction.arguments.grep(Ref).any? { |ref| ref.kind == entry.kind && ref.id == entry.id }
              raise Invalid, 'raw app_call is referenced inside the module'
            end
          end
        end
        bits = (abi.fetch('app_collection') ? 4 : 0) | (abi.fetch('vm_array') ? 2 : 0) | (abi.fetch('vm_hash') ? 1 : 0)
        helpers = HostCodecNativeIR::TEMPLATES.fetch(bits.to_s).bind(constants: {heap_floor: floor}).bound_fields.map { |record| AssemblyField.new(:native, record) }
        record = field.value.merge('id' => 'hce_raw_app_call', 'exports' => [])
        fields = assembly.fields.map { |candidate| candidate.equal?(field) ? AssemblyField.new(:native, record) : candidate }
        Assembly.new(fields + helpers)
      end

      # Contract-owned caller supplies already validated metadata. No legacy
      # transform is generated here and no executable WAT is parsed into IR.
      def write(assembly, floor:, abi:, source_hash:)
        transformed = transform(assembly, floor: floor, abi: abi)
        writer = AssemblyWatWriter.new
        fields = transformed.fields.map do |field|
          if field.definition.id == 'hce_raw_app_call'
            record = field.value
            params = record.fetch('params').map { |name,type| "(param #{name && "$#{name} "}#{type})" }
            locals = record.fetch('locals').map { |name,type| "(local #{name && "$#{name} "}#{type})" }
            result = "(result #{record.fetch('results').join(' ')})"
            # Preserve the removed inline export's separator for the existing
            # independent contract's exact top-level form comparison.
            "(func $hce_raw_app_call  #{(params+[result]+locals).join(' ')} #{NativeFoldedRecipeIR::Writer.sequence(record.fetch('body'))})"
          else
            writer.write_field(field)
          end
        end
        marker = ";; #{HostCodecEntryContract::VERSION} source_hash=#{source_hash}"
        wat = "(module\n" + fields.take(assembly.fields.length).join("\n") + "\n#{marker}\n" + fields.drop(assembly.fields.length).join("\n") + "\n)"
        [wat, transformed]
      end

      def apply(assembly)
        input = AssemblyEmission.new(AssemblyWatWriter.new.write(assembly), assembly: assembly)
        wat, manifest = HostCodecEntryContract.apply(input, opt_in: true)
        transformed = transform(assembly, floor: manifest.fetch('heap_floor'), abi: manifest.fetch('abi'))
        Result.new(assembly: transformed, wat: wat.freeze, manifest: ModuleIR.freeze_copy(manifest)).freeze
      end
    end

    # Explicit typed payload on the exact String returned by the generator.
    # No ambient registry, monkeypatch, or WAT-to-IR reconstruction is used.
    class AssemblyEmission < String
      VERIFIED_BINDINGS = ObjectSpace::WeakMap.new
      attr_reader :assembly
      def initialize(bytes, assembly:)
        raise Invalid, 'module assembly IR required' unless assembly.instance_of?(Assembly)
        canonical = AssemblyWatWriter.new.write(assembly).freeze
        raise Invalid, 'emission bytes do not match Assembly' unless bytes == canonical
        super(bytes)
        @assembly = assembly
        @verified_binding = [assembly, canonical].freeze
        VERIFIED_BINDINGS[self] = @verified_binding
        @digest = Digest::SHA256.hexdigest(bytes.b).freeze
        freeze
      end
      def checked_assembly
        binding = VERIFIED_BINDINGS[self]
        canonical = if binding && frozen? && binding.first.equal?(@assembly)
          binding.last
        elsif @assembly.instance_of?(Assembly)
          # Duplicated or reconstructed emissions have no identity certificate.
          # Keep the independent rendering check for that boundary.
          AssemblyWatWriter.new.write(@assembly)
        end
        unless @assembly.instance_of?(Assembly) && @digest == Digest::SHA256.hexdigest(b) && self == canonical
          raise Invalid, 'Assembly emission binding changed'
        end
        @assembly
      end
    end
  end
end
