# frozen_string_literal: true
require 'digest'
require 'json'
require 'set'
module ChiburuPrototype
  # Normal-return frame facts only. No return type or deletion authority.
  # Fixed calls pass the outgoing argv, never the caller frame, to a fresh
  # Ruby invocation. Explicit integer Array storage reads have no Ruby callback.
  module FixedCoreCallFrames
    VERSION='core-call-register-prefix-v3-reconstructed'.freeze
    SOURCE_SHA256=Digest::SHA256.file(__FILE__).hexdigest.freeze
    PATHS=%w[core_fixed_bindings.rb core_operations.rb core_operations_runtime_ir.rb
      core_operations_runtime.rb ../../capture/core_installation.rb closure_class_contract.rb
      irep_storage_ir.rb irep_runtime_ir.rb irep_frame_ir.rb shared_frame_ir.rb
      object_vm_send_ir.rb object_builtin_native_ir.rb vm_object_parity.rb
      array_completion_runtime.rb generic_generator.rb ../../capture/native_core.rb
      app_keyword_entry.rb closure_values.rb irep_body_ir.rb irep_flow_ir.rb
      source_site_ir.rb module_ir.rb module_assembly_ir.rb assembly_render_session.rb
      frame_transfer_ir.rb vm_execution_native_ir.rb generic_runtime_native_ir.rb
      object_native_ir.rb native_collection_runtime_ir.rb
      native_ir/object_builtin_recipes.json vm_object_parity.folded-ir.json
      vm_object_parity.native-ir.json native_ir/folded/generic_runtime_execution.json
      native_templates/collections/folded/array_completion_runtime.json].freeze
    MANIFEST=File.join(__dir__,'fixed_core_call_frames_sources.json').freeze
    MANIFEST_SHA256=Digest::SHA256.file(MANIFEST).hexdigest.freeze
    module_function
    def source_paths = [__FILE__,MANIFEST,*PATHS.map{|p|File.join(__dir__,p)}]
    def current?
      return false unless Digest::SHA256.file(__FILE__).hexdigest==SOURCE_SHA256
      return false unless Digest::SHA256.file(MANIFEST).hexdigest==MANIFEST_SHA256
      expected=JSON.parse(File.read(MANIFEST))
      expected.keys.sort==PATHS.sort && expected.all?{|name,sha|Digest::SHA256.file(File.join(__dir__,name)).hexdigest==sha}
    rescue StandardError
      false
    end
    def issue(records,ids,definitions)
      return nil unless current? && definitions.is_a?(Hash) && !definitions.empty?
      Scope.send(:new,records,ids,definitions)
    end
    class Scope
      def initialize(records,ids,definitions)
        @ids=ids.to_set.freeze
        @definitions=JSON.parse(JSON.generate(definitions))
        @records=records
      end
      private_class_method :new
      def current? = FixedCoreCallFrames.current?
      def preserves_prefix?(record,ins)
        return false unless @ids.include?(record['id']) && %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
        a,index,count=ins['args'];argc=ins['op'].end_with?('0') ? 0 : count
        return false unless a.is_a?(Integer) && index.is_a?(Integer) && argc.is_a?(Integer) && argc.between?(0,14) && a>=0 && a+argc<record['nregs']
        return true if ins['core_operation']=='__core_array_get' && argc==1
        name=record['symbols'][index];target=ins['core_fixed']
        target.is_a?(Hash) && @definitions[name]==target && target['name']==name &&
          @ids.include?(target['id']) && @records.key?(target['id'])
      end
      def local_update?(record,ins)
        a,b,c=ins['args']
        @ids.include?(record['id']) && %w[ADDILV SUBILV].include?(ins['op']) &&
          a.is_a?(Integer) && a.between?(1,record['nlocals']-1) &&
          b.is_a?(Integer) && b.between?(record['nlocals'],record['nregs']-1) && c.is_a?(Integer)
      end
      def evidence
        {'version'=>FixedCoreCallFrames::VERSION,'source_current'=>current?,
          'return_type_inferred'=>false,'deletion_authority'=>false}
      end
    end
  end
end
