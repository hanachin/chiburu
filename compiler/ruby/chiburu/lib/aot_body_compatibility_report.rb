# frozen_string_literal: true
require 'digest'
require_relative 'module_assembly_ir'

module ChiburuPrototype
  module ModuleIR
    # A historical manifest format, deliberately separate from IR equality.
    # Only the declared function name is normalized, exactly as before.
    class AOTBodyCompatibilityReport
      def initialize(fields)
        @fields=fields.dup.freeze
        ids=@fields.map do |field|
          raise Invalid,'expected a retained AOT frame' unless field.instance_of?(AssemblyField) && field.style==:frame && field.definition.id.match?(/\Avm_aot_\d+\z/)
          field.definition.id
        end
        raise Invalid,'duplicate AOT report function' unless ids.uniq==ids
        freeze
      end
      def body_sha256
        writer=AssemblyWatWriter.new
        @fields.to_h do |field|
          id=field.definition.id.delete_prefix('vm_aot_')
          text=writer.write_field(field)
          prefix="(func $vm_aot_#{id} "
          raise Invalid,'AOT declaration does not match retained function' unless text.start_with?(prefix)
          digest=Digest::SHA256.new
          digest.update('(func $vm_aot_BODY ')
          digest.update(text.byteslice(prefix.bytesize..))
          [id,digest.hexdigest]
        end.freeze
      end
    end
  end
end
