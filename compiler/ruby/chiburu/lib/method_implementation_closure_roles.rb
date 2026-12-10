# frozen_string_literal: true

require_relative 'object_graph'
require_relative 'callable_body_closure'
require 'digest'
require 'set'

module ChiburuPrototype
  # Classifies snapshot Closure objects by their serialized role. This is a
  # candidate census only: callers must still prove complete runtime entry
  # coverage before using the result to omit an execution-analysis root.
  module MethodImplementationClosureRoles
    VERSION = 'method-implementation-closure-roles-v1'
    MAX_OBJECT_ID = 2**64

    # These sources define the schema, object-reference encoding, Closure
    # descriptor creation, method-value representation, and snapshot roots.
    # If any changes, the pinned field inventory below needs a fresh review.
    SOURCE_PINS = {
      'lib/object_graph.rb' => 'c23244b6e616b37a7068da37b50a7fe92f1cd7dd1b2bdb8917dc80f315cab65f',
      'lib/guest_object_graph.rb' => 'b68dc8062b5b65f8811737e85747265c08272c85593562a8c99940c8b4210a72',
      'lib/guest_core_definitions.rb' => '1c58c6ccd19eef77edb528c029615843c226b18658febe8757cf01de708f8716',
      'lib/guest_reflection.rb' => 'f4b13a8662fcc39b3f5a68692ed4bde9bb17671bfe60e2e625fd6073bd87b12b',
      'lib/guest_method_values.rb' => '376cca6fe69bb24088aaec5a20cfec22ec5de4d7629f4e5bb63829de10cf0cfb',
      'lib/guest_vm.rb' => '84cb9e6d89275cdbe1ecfb6c71b6751c8fb1c36d2ca3fa71a1a836d277889186',
      'lib/closure_snapshot.rb' => '75062843c8c728c77817e5fd1e3b50fe584aec940794e7c36ad46279a4709874',
      'lib/request_reference_flow.rb' => '412c4f28937f8b4868821b8c449941856fb8b73842f63d095b92fe4fe1726007',
      'lib/opcodes.rb' => 'd171430c07a9eea1a68d538418b6063a1e5bbb72e7f916b14aa1d29d4e0abe22',
      'lib/wat_generator.rb' => '8377c5e4f70e798c32a635175139c29635783727d25ef1b883941148e8837797',
      'lib/app_instances.rb' => '0f3fc2e066b8279c12a1e874e19c5c269b1c1e4018b453f11351eefb48f76518',
      'lib/proc_api_aot.rb' => 'f4149bfd53dd4ecc09a0c8fa000250a21c2ed36c73117cd894dbd361297acf95',
      'lib/proc_closure.rb' => '579214ae7a4d48a24e887670ad3f9da95d84892c9a217ed2f64f78840a65909d',
      'lib/instance_receivers.rb' => '2f057dc95475e830305edbb3326f49e73824bb8c79ff599e907cc0dc0bc40718',
      'lib/graph_lowering.rb' => '58b3cb755feb9fa20b94e9bd44a98a94c0299efc7ecf90f29e8330877da7d741',
      'lib/hash_default_callback.rb' => '2f198fcce46f9a33504603d075907ddce2fc23d96423dd45c271950f0faccfe7',
      'lib/generic_generator.rb' => '85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60',
      'lib/lexical_super_runtime.rb' => '1a704f98469de8cf81679316bef73acd66be79668d809b02baa78d2e6784aad1',
      'lib/callable_body_closure.rb' => '260431e7e803d222f5b47f7b77595f3047b51014596256968388d5450739945d',
      'lib/guest_source_loader.rb' => '58f2f8f3d9292714e5622dc76f470cdfd21e83ccf98628eafcf216a57a4a33fd',
      'lib/core_fixed_bindings.rb' => '57ae5d6259560bce7d9fedbc4d646abd11b08c472a0e459e9da89705ccee8a2b',
      'lib/autoload_source_importer.rb' => 'abd71ab2f64dd91dd3f7dc7de5ff5988e01e3c803359b5c11d6c4dce5028b7ee',
      'lib/core_library_parity.rb' => '0702cce647e46d388da517adc5e4527861525b6b5cca775db0e999539c25b148',
      'lib/native_value_runtime.rb' => '2cadafdcb3dc5f2d3f9e5fbebda1d456e7d6f42d7df6393fb35f6a8dc64684c3',
      'lib/native_values.rb' => '68c179b2c0ef207e3b14e65b7d142ce1f7ca12ce71d6cd9adeb562426d271762',
      'lib/core_semantic_upgrade.rb' => '4df5722f46e8d9906dc53f856611d30a56cb73c82dfc8320b5885a55a4c5fb73',
      'lib/guest_init_runtime_apis.rb' => 'eb16cba838c734f27157c5e8900046913104acd593b58525250f819cb9a99a8c',
      'lib/defined_constant_lowering.rb' => 'e9b140f23cfeea9baf67029bcfa08205cbd5404ba18a653a02e3efc443d37a3f',
      'lib/keyword_default_local_lowering.rb' => 'e5f1f250314e81aee1e3e4e4a946f1922567c9f157326baf62ba7f89366cbeb7',
      'lib/implicit_super_block_lowering.rb' => '551d65c06636f0fe5bead2b55b1c2447b4e3cb2ccb4f1fec91e969b61df20e41'
    }.freeze

    TOP_LEVEL_FIELDS = %w[
      abi_version builtin_semantics classes closure_codec closure_contract
      core_fixed_definitions core_methods core_records_roots float_value_contract
      guest_environment heap_codec initialization_eval_units irep_nesting
      irep_owners irep_ruby2_keywords ireps main_object_id method_closures
      method_definition_names method_definition_tokens method_native_aliases
      method_ruby2_keywords method_visibility methods mrbc_format
      mutex_value_contract object_graph_codec object_graph_contract objects
      root_app_id schema_version shapes source_digest source_loader symbols
      native_enum_step_definitions value_codec
    ].to_set.freeze

    REQUIRED_TOP_LEVEL_FIELDS = %w[
      schema_version value_codec heap_codec root_app_id main_object_id classes
      methods core_methods objects ireps method_closures object_graph_codec
      object_graph_contract
    ].to_set.freeze

    OBJECT_FIELDS = {
      'Array' => %w[class elements frozen id ivars kind],
      'Cell' => %w[id kind value],
      'ClassRef' => %w[frozen id kind name],
      'Closure' => %w[break_home constructor_chain creation_kind
        defined_super_method_entry defined_super_method_name env frozen id irep
        kind method_definition orphan return_guard_env return_home self strict
        visibility_scope],
      'Env' => %w[cells closed id kind parent scope_irep],
      'Float' => %w[bits frozen id kind],
      'Hash' => %w[class compare_by_identity default default_mode default_proc
        entries frozen id ivars key_hashes kind ruby2_keywords_hash],
      'Instance' => %w[class environment_values frozen guest_environment id ivars
        kind main method_value shape_id singleton_class],
      'Mutex' => %w[class frozen id ivars kind locked],
      'String' => %w[bytes encoding frozen id kind string_mode],
      'VisibilityScope' => %w[default frozen id kind module_function owner self]
    }.transform_values { |fields| fields.to_set.freeze }.freeze

    CLASS_FIELDS = %w[
      anonymous builtin class_variables constants date_core display_name frozen
      file_constants_core host_initialization_api id includes ivars module
      monitor_core native_methods private_constants random_core reopened
      singleton_class singleton_of socket_core super undefined_methods
    ].to_set.freeze

    IREP_FIELDS = %w[
      catch_handlers children clen debug_source_maps id ilen instructions local_names
      method_proc_capture_holder nlocals nregs pool position rlen source_location
      symbols
    ].to_set.freeze

    INSTRUCTION_FIELDS = %w[
      aot_jump_target args core_fixed core_operation extension op pc proc_api_strict size
    ].to_set.freeze

    CATCH_HANDLER_FIELDS = %w[begin end target type].to_set.freeze
    ROLE_INVENTORY_OPCODES = (CallableBodyClosure::KNOWN_OPCODES + %w[LOADGRAPHREF LOADGRAPHVALUE]).to_set.freeze

    SOURCE_LOADER_FIELDS = %w[
      autoload_import autoloads bundle_digest core_apis entry_root environment_sites
      events host_initialization initialization_only_api_sites native_extensions
      plan query_sites record_paths source_roots states version
    ].to_set.freeze
    SOURCE_LOADER_SITE_FIELDS = %w[
      absolute class_variable column constant constant_path constant_segments encoding
      end_offset instance_variable interpolated irep kind line literal method options
      original_sha256 pc receiver_kind segments source_path source_sha256 start_offset
      synthetic_name token
    ].to_set.freeze
    SOURCE_LOADER_ENVIRONMENT_SITE_FIELDS = %w[irep line pc source_path].to_set.freeze
    SOURCE_LOADER_AUTOLOAD_FIELDS = %w[feature name owner path resolution].to_set.freeze
    SOURCE_LOADER_STATE_VALUES = %w[loading loaded].to_set.freeze
    CORE_FIXED_DEFINITION_FIELDS = %w[id name owner].to_set.freeze
    AUTOLOAD_IMPORT_FIELDS = %w[
      autoload_descriptor_count autoload_targets dependencies imported
      initializer_execution native_dependencies original_irep_count
      original_rite_sha256 unresolved_dependencies version
    ].to_set.freeze
    AUTOLOAD_IMPORT_ROW_FIELDS = %w[
      compiled_source_sha256 first_irep irep_count local_to_global_irep_ids
      path query_sites rite_sha256 sha256 source_file_literal_count
    ].to_set.freeze
    AUTOLOAD_IMPORT_TARGET_FIELDS = %w[disposition feature name owner path reason resolution].to_set.freeze
    AUTOLOAD_IMPORT_DEPENDENCY_FIELDS = %w[
      feature kind line resolution resolved_path source_path
    ].to_set.freeze
    INITIALIZATION_EVAL_UNIT_FIELDS = %w[
      bytes defined_constant_lowerings filename implicit_super_block_lowerings
      keyword_default_local_lowerings line lowered_sha256 root_irep sha256
    ].to_set.freeze
    DEFINED_CONSTANT_LOWERING_BASE_FIELDS = %w[
      kind literal synthetic_name token source_path line column start_offset
      end_offset original_sha256
    ].to_set.freeze
    DEFINED_CONSTANT_LOWERING_SCHEMAS = {
      'defined_constant' => (DEFINED_CONSTANT_LOWERING_BASE_FIELDS + %w[constant]).to_set.freeze,
      'defined_class_variable' => (DEFINED_CONSTANT_LOWERING_BASE_FIELDS + %w[class_variable]).to_set.freeze,
      'defined_instance_variable' => (DEFINED_CONSTANT_LOWERING_BASE_FIELDS + %w[instance_variable]).to_set.freeze,
      'defined_constant_path' => (DEFINED_CONSTANT_LOWERING_BASE_FIELDS + %w[constant_path segments absolute]).to_set.freeze,
      'defined_method_call' => (DEFINED_CONSTANT_LOWERING_BASE_FIELDS + %w[
        method receiver_kind constant_segments absolute
      ]).to_set.freeze,
      'defined_forwarding_super' => (DEFINED_CONSTANT_LOWERING_BASE_FIELDS + %w[method_scope]).to_set.freeze
    }.freeze
    KEYWORD_DEFAULT_LOWERING_FIELDS = %w[
      kind source_path local_name depth synthetic_name token line column
      start_offset end_offset original original_sha256
    ].to_set.freeze
    IMPLICIT_SUPER_LOWERING_FIELDS = %w[
      kind source_path synthetic_name token line column closure_depth start_offset
      original_sha256 source_method_irep_id source_closure_irep_id
      source_block_slot source_upvar_depth input_rite_sha256 normalized_sha256
    ].to_set.freeze

    REQUIRED_METHOD_VALUE_FIELDS = %w[
      body bound definition_token irep native native_target original_name owner
      receiver ruby2_keywords selector
    ].to_set.freeze
    OPTIONAL_METHOD_VALUE_FIELDS = %w[missing_proxy].to_set.freeze
    METHOD_VALUE_FIELDS = (REQUIRED_METHOD_VALUE_FIELDS | OPTIONAL_METHOD_VALUE_FIELDS).freeze

    class Inventory
      def initialize(snapshot)
        @snapshot = snapshot
        @fallback = []
        @objects_by_id = {}
        @irep_ids = Set.new
        @ireps_by_id = {}
        @incoming = Hash.new { |hash, id| hash[id] = [] }
        @method_table_targets = Hash.new { |hash, id| hash[id] = [] }
        @explicit_root_ids = Set.new
        @raw_irep_roots = Hash.new { |hash, id| hash[id] = [] }
        @metadata_irep_references = Hash.new { |hash, id| hash[id] = [] }
        @child_producer_edges = Hash.new { |hash, id| hash[id] = [] }
      end

      def analyze
        validate_source_pins
        validate_snapshot_envelope
        return result([]) unless @fallback.empty?

        inventory_objects
        validate_ireps
        validate_class_records
        validate_root_ids
        inventory_raw_irep_roots
        inventory_initialization_eval_units
        inventory_child_producers
        inventory_references
        validate_method_table
        validate_method_value_descriptors

        candidates = if @fallback.empty?
          table_only_method_definitions
        else
          []
        end
        result(candidates)
      rescue StandardError => error
        @fallback << "role inventory failed closed: #{error.class}"
        result([])
      end

      private

      def validate_source_pins
        actual = {}
        SOURCE_PINS.each do |relative_path, expected_hash|
          path = File.expand_path("../#{relative_path}", __dir__)
          begin
            digest = Digest::SHA256.file(path).hexdigest
          rescue SystemCallError
            digest = nil
          end
          actual[relative_path] = digest
          @fallback << "pinned serializer source changed or is unavailable: #{relative_path}" unless digest == expected_hash
        end
        @source_profile = {
          'status'=>@fallback.empty? ? 'AUTHENTICATED_PINNED_SOURCES' : 'SOURCE_PIN_MISMATCH',
          'source_sha256'=>actual
        }
      end

      def validate_snapshot_envelope
        unless @snapshot.is_a?(Hash) && @snapshot.keys.all? { |key| key.is_a?(String) }
          @fallback << 'snapshot root is not a string-keyed object'
          return
        end

        unknown = @snapshot.keys.to_set - TOP_LEVEL_FIELDS
        missing = REQUIRED_TOP_LEVEL_FIELDS - @snapshot.keys.to_set
        @fallback << "unknown top-level snapshot fields: #{unknown.to_a.sort.inspect}" unless unknown.empty?
        @fallback << "required top-level fields are missing: #{missing.to_a.sort.inspect}" unless missing.empty?
        @fallback << 'schema_version is not schema 4' unless @snapshot['schema_version'] == ObjectGraph::SCHEMA
        @fallback << 'value_codec is not tagged-i64-v1' unless @snapshot['value_codec'] == 'tagged-i64-v1'
        @fallback << 'heap_codec is not header32-v1' unless @snapshot['heap_codec'] == 'header32-v1'
        @fallback << 'object_graph_codec is not object-graph-v2' unless @snapshot['object_graph_codec'] == ObjectGraph::VERSION
        @fallback << 'object_graph_contract does not match this source tree' unless @snapshot['object_graph_contract'] == ObjectGraph.contract
        %w[objects ireps classes methods core_methods method_closures].each do |field|
          next if @snapshot[field].is_a?(Array) || @snapshot[field].is_a?(Hash)
          @fallback << "#{field} has the wrong container type"
        end
      end

      def inventory_objects
        rows = @snapshot['objects']
        return unless rows.is_a?(Array)

        rows.each_with_index do |row, index|
          unless row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) }
            @fallback << "object record #{index} is not a string-keyed object"
            next
          end

          id = row['id']
          kind = row['kind']
          unless id.is_a?(Integer) && id.positive? && id < MAX_OBJECT_ID && !@objects_by_id.key?(id)
            @fallback << "object record #{index} has a duplicate or invalid ID"
          else
            @objects_by_id[id] = row
          end

          allowed = OBJECT_FIELDS[kind]
          if allowed.nil?
            @fallback << "object record #{index} has an unknown kind"
          else
            extra = row.keys.to_set - allowed
            @fallback << "object #{id} has fields outside the pinned #{kind} schema: #{extra.to_a.sort.inspect}" unless extra.empty?
            validate_object_shape(row, kind, id)
          end
        end
      end

      def validate_object_shape(row, kind, id)
        case kind
        when 'Closure'
          required = %w[id kind irep creation_kind env return_home self strict orphan]
          missing = required - row.keys
          @fallback << "Closure #{id} is missing required fields: #{missing.inspect}" unless missing.empty?
          if row.key?('method_definition') && ![true, false].include?(row['method_definition'])
            @fallback << "Closure #{id} has a non-boolean method_definition flag"
          end
        when 'Instance'
          descriptor = row['method_value']
          if row.key?('method_value') && !descriptor.nil?
            unless descriptor.is_a?(Hash) && descriptor.keys.all? { |key| key.is_a?(String) }
              @fallback << "Instance #{id} has a malformed method_value descriptor"
            else
              extra = descriptor.keys.to_set - METHOD_VALUE_FIELDS
              @fallback << "Instance #{id} method_value has unknown fields: #{extra.to_a.sort.inspect}" unless extra.empty?
              missing = REQUIRED_METHOD_VALUE_FIELDS - descriptor.keys.to_set
              @fallback << "Instance #{id} method_value is missing fields: #{missing.to_a.sort.inspect}" unless missing.empty?
            if descriptor.key?('missing_proxy') &&
                (descriptor['missing_proxy'] != true || descriptor['irep'] != -7)
              @fallback << "Instance #{id} method_value has an invalid missing-proxy descriptor"
            end
            end
          end
        when 'Array'
          @fallback << "Array #{id} has no elements array" unless row['elements'].is_a?(Array)
        when 'Hash'
          @fallback << "Hash #{id} has no entries array" unless row['entries'].is_a?(Array)
        when 'Env'
          cells = row['cells']
          @fallback << "Env #{id} has no cells collection" unless cells.is_a?(Hash) || cells.is_a?(Array)
        end
      end

      def validate_ireps
        rows = @snapshot['ireps']
        return unless rows.is_a?(Array)

        rows.each_with_index do |row, index|
          unless row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) }
            @fallback << "IREP record #{index} is not a string-keyed object"
            next
          end
          id = row['id']
          unless id.is_a?(Integer) && id >= 0 && !@irep_ids.include?(id)
            @fallback << "IREP record #{index} has a duplicate or invalid ID"
            next
          end
          @irep_ids << id
          @ireps_by_id[id] = row
          extra = row.keys.to_set - IREP_FIELDS
          @fallback << "IREP #{id} has fields outside the pinned schema: #{extra.to_a.sort.inspect}" unless extra.empty?
          instructions = row['instructions']
          unless instructions.is_a?(Array)
            @fallback << "IREP #{id} has no instruction array"
            next
          end
          instructions.each_with_index do |instruction, instruction_index|
            unless instruction.is_a?(Hash) && instruction.keys.all? { |key| key.is_a?(String) }
              @fallback << "IREP #{id} instruction #{instruction_index} is malformed"
              next
            end
            unless instruction['op'].is_a?(String) && instruction['args'].is_a?(Array)
              @fallback << "IREP #{id} instruction #{instruction_index} has no opcode/operand array"
              next
            end
            unless ROLE_INVENTORY_OPCODES.include?(instruction['op']) &&
                instruction['args'].all? { |argument| argument.is_a?(Integer) }
              @fallback << "IREP #{id} instruction #{instruction_index} has an unknown opcode or non-integer operands"
              next
            end
            extra_instruction = instruction.keys.to_set - INSTRUCTION_FIELDS
            @fallback << "IREP #{id} instruction #{instruction_index} has unknown fields" unless extra_instruction.empty?
          end
          handlers = row['catch_handlers']
          unless handlers.is_a?(Array)
            @fallback << "IREP #{id} has no catch-handler array"
            next
          end
          handlers.each_with_index do |handler, handler_index|
            unless handler.is_a?(Hash) && handler.keys.all? { |key| key.is_a?(String) }
              @fallback << "IREP #{id} catch handler #{handler_index} is malformed"
              next
            end
            extra_handler = handler.keys.to_set - CATCH_HANDLER_FIELDS
            @fallback << "IREP #{id} catch handler #{handler_index} has unknown fields" unless extra_handler.empty?
          end
        end
        @ireps_by_id.each do |id, row|
          children = row['children']
          unless children.is_a?(Array) && children.all? { |child| child.is_a?(Integer) && @irep_ids.include?(child) }
            @fallback << "IREP #{id} has a malformed or dangling children table"
          end
          Array(row['instructions']).each_with_index do |instruction, instruction_index|
            next unless instruction.is_a?(Hash)
            inventory_instruction_object_reference(id, instruction, instruction_index)
            inventory_instruction_irep_reference(id, instruction, instruction_index)
          end
        end
        @fallback << 'method map targets an absent IREP' unless method_maps_target_known_ireps?
      end

      def inventory_instruction_object_reference(irep_id, instruction, index)
        op = instruction['op']
        if op == 'LOADGRAPHREF'
          args = instruction['args']
          unless args.is_a?(Array) && args.length == 2 && args[0].is_a?(Integer) &&
              args[0] >= 0 && args[1].is_a?(Integer) && args[1].positive? &&
              args[1] < MAX_OBJECT_ID && @objects_by_id.key?(args[1])
            @fallback << "IREP #{irep_id} instruction #{index} has a malformed or dangling LOADGRAPHREF object ID"
            return
          end
          @incoming[args[1]] << {'source'=>'irep_raw_object_reference',
            'path'=>"ireps[#{irep_id}].instructions[#{index}]"}
        elsif op.is_a?(String) && op.match?(/GRAPHREF/i)
          @fallback << "IREP #{irep_id} instruction #{index} uses an unreviewed graph-reference opcode"
        end
      end

      def method_maps_target_known_ireps?
        %w[methods core_methods].all? do |field|
          @snapshot[field].all? do |mapping, id|
            mapping.is_a?(String) && id.is_a?(Integer) && id >= 0 && @irep_ids.include?(id)
          end
        end
      end

      def validate_class_records
        classes = @snapshot['classes']
        return unless classes.is_a?(Hash)

        classes.each do |name, metadata|
          unless name.is_a?(String) && metadata.is_a?(Hash) && metadata.keys.all? { |key| key.is_a?(String) }
            @fallback << 'class metadata is malformed'
            next
          end
          extra = metadata.keys.to_set - CLASS_FIELDS
          @fallback << "class #{name} has fields outside the pinned schema: #{extra.to_a.sort.inspect}" unless extra.empty?
        end
      end

      def validate_root_ids
        %w[root_app_id main_object_id].each do |field|
          id = @snapshot[field]
          unless id.is_a?(Integer) && @objects_by_id.key?(id)
            @fallback << "#{field} is missing or does not identify an object"
            next
          end
          @explicit_root_ids << id
        end
        app = @objects_by_id[@snapshot['root_app_id']]
        @fallback << 'root_app_id does not identify an Instance' if app && app['kind'] != 'Instance'
      end

      # These are the snapshot's explicitly IREP-typed execution-root fields.
      # Query-site IREP numbers are checked separately as metadata and are not
      # promoted to roots: GuestSourceLoader revalidates them against RITE.
      def inventory_raw_irep_roots
        fixed = @snapshot['core_fixed_definitions']
        if !fixed.nil? && !fixed.is_a?(Hash)
          @fallback << 'core_fixed_definitions is not an object'
        elsif fixed.is_a?(Hash)
          fixed.each do |name, row|
            unless name.is_a?(String) && row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) }
              @fallback << 'core_fixed_definitions contains a malformed row'
              next
            end
            extra = row.keys.to_set - CORE_FIXED_DEFINITION_FIELDS
            @fallback << "core fixed definition #{name.inspect} has unknown fields" unless extra.empty?
            id = row['id']
            unless row.keys.to_set == CORE_FIXED_DEFINITION_FIELDS && row['name'] == name &&
                row['owner'].is_a?(String) && valid_irep_id?(id)
              @fallback << "core fixed definition #{name.inspect} has a malformed IREP root"
              next
            end
            @raw_irep_roots[id] << {'kind'=>'core_fixed_definition', 'name'=>name}
          end
        end

        enum = @snapshot['native_enum_step_definitions']
        if !enum.nil? && !enum.is_a?(Hash)
          @fallback << 'native_enum_step_definitions is not an object'
        elsif enum.is_a?(Hash)
          enum.each do |name, id|
            unless name.is_a?(String) && valid_irep_id?(id)
              @fallback << "native enum step definition #{name.inspect} has a malformed IREP root"
              next
            end
            @raw_irep_roots[id] << {'kind'=>'native_enum_step_definition', 'name'=>name}
          end
        end
        # The runtime emits its full Array/String enum target table from the
        # pinned CoreLibraryParity source. `methods` is mutated after the
        # target is collected, so a normalized snapshot cannot reveal whether
        # an entry predated that collection. Inventory every possible target
        # from core_methods as a conservative superset, and validate any saved
        # narrowed table as a source-consistent subset.
        @snapshot.fetch('core_methods', {}).each do |name, id|
          next unless name.is_a?(String)
          owner, = name.split('#', 2)
          next unless %w[Array String].include?(owner)
          next unless valid_irep_id?(id)
          @raw_irep_roots[id] << {'kind'=>'array_enum_runtime_target_superset', 'name'=>name}
        end
        if enum.is_a?(Hash)
          enum.each do |name, id|
            owner, selector = name.split('#', 2) if name.is_a?(String)
            unless %w[Array String].include?(owner) && NativeValues::ENUM_STEP_METHODS.include?(selector) &&
                valid_irep_id?(id) && @snapshot.fetch('core_methods', {})[name] == id
              @fallback << "native enum step definition #{name.inspect} is not a source-consistent core-method target"
            end
          end
        end

        core_roots = @snapshot['core_records_roots']
        if !core_roots.nil? && (!core_roots.is_a?(Array) || !core_roots.all? { |id| valid_irep_id?(id) })
          @fallback << 'core_records_roots contains a malformed or absent IREP'
        elsif core_roots.is_a?(Array)
          core_roots.each_with_index do |id, index|
            @raw_irep_roots[id] << {'kind'=>'core_records_root', 'index'=>index}
          end
        end

        source = @snapshot['source_loader']
        return if source.nil?
        unless source.is_a?(Hash) && source.keys.all? { |key| key.is_a?(String) }
          @fallback << 'source_loader is not a string-keyed object'
          return
        end
        extra = source.keys.to_set - SOURCE_LOADER_FIELDS
        @fallback << "source_loader has unknown fields: #{extra.to_a.sort.inspect}" unless extra.empty?
        @fallback << 'source_loader has an unknown version' unless source['version'] == 'callsite-loader-v1'

        if source.key?('entry_root')
          id = source['entry_root']
          if valid_irep_id?(id)
            @raw_irep_roots[id] << {'kind'=>'source_loader_entry_root'}
          else
            @fallback << 'source_loader.entry_root is malformed or absent from the IREP table'
          end
        end
        source_roots = source['source_roots']
        if source_roots.is_a?(Hash)
          source_roots.each do |path, id|
            unless path.is_a?(String) && valid_irep_id?(id)
              @fallback << 'source_loader.source_roots contains a malformed or absent IREP'
              next
            end
            @raw_irep_roots[id] << {'kind'=>'source_loader_source_root', 'path'=>path}
          end
        elsif source.key?('source_roots')
          @fallback << 'source_loader.source_roots is not an object'
        end
        validate_source_loader_metadata(source)
      end

      def validate_source_loader_metadata(source)
        %w[query_sites environment_sites].each do |field|
          rows = source[field]
          next if rows.nil? && !source.key?(field)
          unless rows.is_a?(Array)
            @fallback << "source_loader.#{field} is not an array"
            next
          end
          rows.each_with_index do |row, index|
            allowed = field == 'query_sites' ? SOURCE_LOADER_SITE_FIELDS : SOURCE_LOADER_ENVIRONMENT_SITE_FIELDS
            unless row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) } &&
                (row.keys.to_set - allowed).empty?
              @fallback << "source_loader.#{field}[#{index}] has an unknown or malformed shape"
              next
            end
            irep = row['irep']
            pc = row['pc']
            record = @ireps_by_id[irep]
            has_instruction = record && record['instructions'].any? do |instruction|
              instruction['pc'] == pc
            end
            unless valid_irep_id?(irep) && pc.is_a?(Integer) && has_instruction
              @fallback << "source_loader.#{field}[#{index}] is not bound to an existing RITE instruction"
            end
          end
        end

        autoloads = source['autoloads']
        if autoloads.is_a?(Array)
          autoloads.each_with_index do |row, index|
            unless row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) } &&
                (row.keys.to_set - SOURCE_LOADER_AUTOLOAD_FIELDS).empty?
              @fallback << "source_loader.autoloads[#{index}] has an unknown or malformed shape"
            end
          end
        elsif source.key?('autoloads')
          @fallback << 'source_loader.autoloads is not an array'
        end

        states = source['states']
        if states.is_a?(Hash)
          states.each do |path, state|
            unless path.is_a?(String) && SOURCE_LOADER_STATE_VALUES.include?(state)
              @fallback << 'source_loader.states contains an unknown state or malformed path'
            end
          end
        elsif source.key?('states')
          @fallback << 'source_loader.states is not an object'
        end

        import = source['autoload_import']
        validate_autoload_import(import, source) if source.key?('autoload_import')
      end

      def validate_autoload_import(import, source)
        unless import.is_a?(Hash) && import.keys.all? { |key| key.is_a?(String) }
          @fallback << 'source_loader.autoload_import is not a string-keyed object'
          return
        end
        extra = import.keys.to_set - AUTOLOAD_IMPORT_FIELDS
        @fallback << "source_loader.autoload_import has unknown fields: #{extra.to_a.sort.inspect}" unless extra.empty?
        unless import['version'] == 'autoload-inert-import-v1' && import['original_irep_count'].is_a?(Integer) &&
            import['original_irep_count'] >= 0 && import['original_irep_count'] <= @irep_ids.length &&
            import['autoload_descriptor_count'].is_a?(Integer) && import['autoload_descriptor_count'] >= 0 &&
            import['original_rite_sha256'].is_a?(String) && import['original_rite_sha256'].match?(/\A[0-9a-f]{64}\z/)
          @fallback << 'source_loader.autoload_import has malformed source identity fields'
        end
        %w[autoload_targets imported dependencies native_dependencies unresolved_dependencies].each do |field|
          next unless import.key?(field)
          rows = import[field]
          unless rows.is_a?(Array)
            @fallback << "source_loader.autoload_import.#{field} is not an array"
            next
          end
          rows.each_with_index do |row, index|
            allowed = field == 'imported' ? AUTOLOAD_IMPORT_ROW_FIELDS :
              field == 'autoload_targets' ? AUTOLOAD_IMPORT_TARGET_FIELDS : AUTOLOAD_IMPORT_DEPENDENCY_FIELDS
            unless row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) } &&
                (row.keys.to_set - allowed).empty?
              @fallback << "source_loader.autoload_import.#{field}[#{index}] has an unknown or malformed shape"
            end
          end
        end

        imported = import['imported']
        return unless imported.is_a?(Array)
        source_roots = source['source_roots'].is_a?(Hash) ? source['source_roots'] : {}
        imported.each_with_index do |row, index|
          next unless row.is_a?(Hash)
          path = row['path']
          first = row['first_irep']
          count = row['irep_count']
          id_map = row['local_to_global_irep_ids']
          expected_local_ids = (1..(count.is_a?(Integer) && count.positive? ? count : 0)).map(&:to_s).to_set
          valid_map = id_map.is_a?(Hash) && id_map.keys.to_set == expected_local_ids &&
            id_map.values.all? { |id| valid_irep_id?(id) } && id_map.values.uniq.length == id_map.length
          unless path.is_a?(String) && valid_irep_id?(first) && count.is_a?(Integer) && count.positive? &&
              first + count <= @irep_ids.length && valid_map && source_roots[path] == first &&
              row['sha256'].is_a?(String) && row['sha256'].match?(/\A[0-9a-f]{64}\z/) &&
              row['rite_sha256'].is_a?(String) && row['rite_sha256'].match?(/\A[0-9a-f]{64}\z/)
            @fallback << "source_loader.autoload_import.imported[#{index}] has a malformed or unbound IREP range"
            next
          end
          expected_ids = (first...(first + count)).to_a
          @fallback << "source_loader.autoload_import.imported[#{index}] IREP map is not contiguous" unless id_map.values.sort == expected_ids
        end
      end

      def valid_irep_id?(id)
        id.is_a?(Integer) && id >= 0 && @irep_ids.include?(id)
      end

      # Eval-unit rows are provenance metadata for initializer-only execution.
      # Their raw IREP numbers are not independent runtime roots, but retaining
      # an exact candidate-IREP collision is a conservative role decision.
      def inventory_initialization_eval_units
        return unless @snapshot.key?('initialization_eval_units')
        units = @snapshot['initialization_eval_units']
        unless units.is_a?(Array)
          @fallback << 'initialization_eval_units is not an array'
          return
        end

        units.each_with_index do |unit, index|
          unless unit.is_a?(Hash) && unit.keys.all? { |key| key.is_a?(String) }
            @fallback << "initialization_eval_units[#{index}] is malformed"
            next
          end
          extra = unit.keys.to_set - INITIALIZATION_EVAL_UNIT_FIELDS
          missing = INITIALIZATION_EVAL_UNIT_FIELDS - unit.keys.to_set
          @fallback << "initialization_eval_units[#{index}] has unknown fields: #{extra.to_a.sort.inspect}" unless extra.empty?
          @fallback << "initialization_eval_units[#{index}] is missing fields: #{missing.to_a.sort.inspect}" unless missing.empty?
          root = unit['root_irep']
          unless valid_irep_id?(root)
            @fallback << "initialization_eval_units[#{index}] has an absent root_irep reference"
          else
            @metadata_irep_references[root] << {'kind'=>'initialization_eval_unit_metadata', 'index'=>index}
          end
          %w[bytes line].each do |field|
            @fallback << "initialization_eval_units[#{index}].#{field} is malformed" unless unit[field].is_a?(Integer) && unit[field] >= 0
          end
          %w[filename].each do |field|
            @fallback << "initialization_eval_units[#{index}].#{field} is malformed" unless unit[field].is_a?(String)
          end
          %w[sha256 lowered_sha256].each do |field|
            unless unit[field].is_a?(String) && unit[field].match?(/\A[0-9a-f]{64}\z/)
              @fallback << "initialization_eval_units[#{index}].#{field} is malformed"
            end
          end

          validate_eval_lowering_rows(unit, 'defined_constant_lowerings', index,
            DEFINED_CONSTANT_LOWERING_SCHEMAS)
          validate_eval_lowering_rows(unit, 'keyword_default_local_lowerings', index,
            {'keyword_default_local_read'=>KEYWORD_DEFAULT_LOWERING_FIELDS})
          validate_eval_lowering_rows(unit, 'implicit_super_block_lowerings', index,
            {'implicit_super_block'=>IMPLICIT_SUPER_LOWERING_FIELDS})
        end
      end

      def validate_eval_lowering_rows(unit, field, unit_index, schemas)
        rows = unit[field]
        unless rows.is_a?(Array)
          @fallback << "initialization_eval_units[#{unit_index}].#{field} is not an array"
          return
        end
        rows.each_with_index do |row, row_index|
          unless row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) }
            @fallback << "initialization_eval_units[#{unit_index}].#{field}[#{row_index}] is malformed"
            next
          end
          allowed_fields = schemas[row['kind']]
          unless allowed_fields
            @fallback << "initialization_eval_units[#{unit_index}].#{field}[#{row_index}] has an unknown kind"
            next
          end
          extra = row.keys.to_set - allowed_fields
          missing = allowed_fields - row.keys.to_set
          @fallback << "initialization_eval_units[#{unit_index}].#{field}[#{row_index}] has unknown fields" unless extra.empty?
          @fallback << "initialization_eval_units[#{unit_index}].#{field}[#{row_index}] is missing fields" unless missing.empty?

          row.each do |key, value|
            next if key == 'kind'
            valid = case key
            when 'literal'
              value == true
            when 'absolute', 'method_scope'
              [true, false].include?(value)
            when 'line', 'column', 'start_offset', 'end_offset', 'depth', 'closure_depth',
                'source_block_slot', 'source_upvar_depth'
              value.is_a?(Integer) && value >= 0
            when 'segments', 'constant_segments'
              value.nil? || (value.is_a?(Array) && value.all? { |part| part.is_a?(String) })
            when 'original_sha256', 'input_rite_sha256', 'normalized_sha256'
              value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
            when 'source_method_irep_id', 'source_closure_irep_id'
              value.is_a?(Integer) && valid_irep_id?(value)
            else
              value.is_a?(String)
            end
            @fallback << "initialization_eval_units[#{unit_index}].#{field}[#{row_index}].#{key} is malformed" unless valid
          end

          if row['kind'] == 'implicit_super_block'
            base_keys = %w[
              kind source_path synthetic_name token line column closure_depth start_offset original_sha256
            ].to_set
            normalized_keys = (base_keys + %w[
              source_method_irep_id source_closure_irep_id source_block_slot
              source_upvar_depth input_rite_sha256 normalized_sha256
            ]).to_set
            unless row.keys.to_set == base_keys || row.keys.to_set == normalized_keys
              @fallback << "initialization_eval_units[#{unit_index}].#{field}[#{row_index}] has a partial normalized IREP annotation"
            end
            %w[source_method_irep_id source_closure_irep_id].each do |irep_field|
              next unless row.key?(irep_field) && valid_irep_id?(row[irep_field])
              @metadata_irep_references[row[irep_field]] << {
                'kind'=>"initialization_eval_unit_#{irep_field}", 'index'=>unit_index, 'row'=>row_index
              }
            end
          end
        end
      end

      def inventory_instruction_irep_reference(irep_id, instruction, index)
        return unless instruction.key?('core_fixed')
        target = instruction['core_fixed']
        definition = if target.is_a?(Hash) && target['name'].is_a?(String)
          @snapshot.fetch('core_fixed_definitions', {})[target['name']]
        end
        unless target.is_a?(Hash) && target.keys.to_set == CORE_FIXED_DEFINITION_FIELDS &&
            target['id'].is_a?(Integer) && target['name'].is_a?(String) && target['owner'].is_a?(String) &&
            valid_irep_id?(target['id']) && definition.is_a?(Hash) &&
            definition['name'] == target['name'] && definition['owner'] == target['owner']
          @fallback << "IREP #{irep_id} instruction #{index} has an unknown or mismatched core_fixed IREP target"
          return
        end
        @raw_irep_roots[target['id']] << {
          'kind'=>'core_fixed_instruction_target', 'parent_irep'=>irep_id,
          'instruction_index'=>index, 'name'=>target['name']
        }
      end

      def inventory_child_producers
        @ireps_by_id.each do |parent_id, record|
          children = record['children']
          instructions = record['instructions']
          next unless children.is_a?(Array) && instructions.is_a?(Array)
          instructions.each_with_index do |instruction, instruction_index|
            op = instruction['op']
            operand = CallableBodyClosure::CHILD_OPERANDS[op]
            next unless operand
            args = instruction['args']
            child_index = args[operand] if args.is_a?(Array) && args.length > operand
            unless child_index.is_a?(Integer) && child_index >= 0 && child_index < children.length
              @fallback << "IREP #{parent_id} instruction #{instruction_index} has a malformed #{op} child slot"
              next
            end
            target = children[child_index]
            unless valid_irep_id?(target)
              @fallback << "IREP #{parent_id} instruction #{instruction_index} targets an absent child IREP"
              next
            end
            @child_producer_edges[target] << {
              'parent_irep'=>parent_id,
              'pc'=>instruction['pc'],
              'op'=>op,
              'child_index'=>child_index,
              'producer_kind'=>CallableBodyClosure::PRODUCER_KINDS.fetch(op)
            }
          end
        end
      end

      def inventory_references
        rows = @snapshot['objects']
        if rows.is_a?(Array)
          rows.each do |row|
            next unless row.is_a?(Hash) && row['id'].is_a?(Integer)
            row.each do |key, value|
              next if key == 'id'
              walk(value, "objects[#{row['id']}].#{key}", 'object_field')
            end
          end
        end

        @snapshot.each do |key, value|
          next if key == 'objects' || key == 'method_closures'
          walk(value, key, 'top_level')
        end

        table = @snapshot['method_closures']
        return unless table.is_a?(Hash)
        table.each do |mapping, descriptor|
          walk(descriptor, "method_closures[#{mapping.inspect}]", 'method_table')
        end
      end

      def walk(value, path, source)
        case value
        when Hash
          if value.key?('ref')
            ref = value['ref']
            unless value.keys == ['ref'] && ref.is_a?(Integer) && ref.positive? && ref < MAX_OBJECT_ID
              @fallback << "#{path} contains a noncanonical tagged reference"
            else
              @incoming[ref] << {'source'=>source, 'path'=>path}
              @fallback << "#{path} references an object outside the catalog" unless @objects_by_id.key?(ref)
            end
          end
          value.each do |key, child|
            walk(child, "#{path}.#{key}", source) unless key == 'ref'
          end
        when Array
          value.each_with_index { |child, index| walk(child, "#{path}[#{index}]", source) }
        end
      end

      def validate_method_table
        table = @snapshot['method_closures']
        methods = @snapshot['methods']
        core_methods = @snapshot['core_methods']
        return unless table.is_a?(Hash) && methods.is_a?(Hash) && core_methods.is_a?(Hash)

        table.each do |mapping, descriptor|
          unless mapping.is_a?(String) && descriptor.is_a?(Hash) && descriptor.keys == ['ref'] &&
              descriptor['ref'].is_a?(Integer)
            @fallback << 'method_closures contains a noncanonical descriptor'
            next
          end
          id = descriptor['ref']
          closure = @objects_by_id[id]
          unless closure && closure['kind'] == 'Closure'
            @fallback << 'method_closures targets a non-Closure object'
            next
          end
          target_irep = closure['irep']
          map_values = [methods[mapping], core_methods[mapping]].compact
          unless target_irep.is_a?(Integer) && @irep_ids.include?(target_irep) &&
              !map_values.empty? && map_values.all? { |mapped_irep| mapped_irep == target_irep }
            @fallback << "method_closures mapping #{mapping.inspect} disagrees with its retained method IREP"
            next
          end
          @method_table_targets[id] << mapping
        end
      end

      def validate_method_value_descriptors
        @objects_by_id.each do |id, object|
          descriptor = object['method_value']
          next unless descriptor.is_a?(Hash)
          unless descriptor['irep'].is_a?(Integer)
            @fallback << "Instance #{id} method_value has no integer IREP target"
          else
            target = descriptor['irep']
            @fallback << "Instance #{id} method_value targets an absent IREP" if target >= 0 && !@irep_ids.include?(target)
          end
          body = descriptor['body']
          unless body.nil? || (body.is_a?(Hash) && body.keys == ['ref'] && body['ref'].is_a?(Integer))
            @fallback << "Instance #{id} method_value has a noncanonical body reference"
          end
        end
      end

      def table_only_method_definitions
        closures = @objects_by_id.values.select { |row| row['kind'] == 'Closure' }
        closures.filter_map do |closure|
          id = closure['id']
          next unless closure['method_definition'] == true
          table_refs = @incoming[id].select { |edge| edge['source'] == 'method_table' }
          other_refs = @incoming[id].reject { |edge| edge['source'] == 'method_table' }
          mappings = @method_table_targets[id]
          has_saved_method_irep = @objects_by_id.values.any? do |object|
            descriptor = object['method_value']
            descriptor.is_a?(Hash) && descriptor['irep'] == closure['irep']
          end
          next if table_refs.empty? || other_refs.any? || mappings.empty?
          next if @explicit_root_ids.include?(id) || has_saved_method_irep
          next unless @raw_irep_roots[closure['irep']].empty?
          next unless @metadata_irep_references[closure['irep']].empty?

          {'object_id'=>id, 'irep'=>closure['irep'], 'method_closure_mappings'=>mappings.sort,
            'child_producer_edges'=>@child_producer_edges[closure['irep']].sort_by do |edge|
              [edge['parent_irep'], edge['pc'], edge['child_index']]
            end}
        end.sort_by { |row| row['object_id'] }
      end

      def result(candidates)
        fallback = @fallback.uniq.sort
        if !fallback.empty?
          candidates = []
        end
        {
          'version'=>VERSION,
          'status'=>fallback.empty? ? 'PASS_CANDIDATE_ROLES' : 'FALLBACK_ALL_CLOSURES',
          'authority'=>{
            'execution_root_suppression_authorized'=>false,
            'selection_authorized'=>false,
            'retention_authorized'=>false,
            'body_release'=>false
          },
          'complete_snapshot_inventory'=>fallback.empty?,
          'candidate_only'=>true,
          'object_catalog_is_incoming_root'=>false,
          'object_record_id_is_incoming_reference'=>false,
          'role_proof'=>{
            'incoming_tagged_references_complete'=>fallback.empty?,
            'raw_irep_root_ids'=>@raw_irep_roots.select { |_, roots| !roots.empty? }.keys.sort,
            'raw_irep_root_kinds'=>@raw_irep_roots.values.flatten.group_by { |root| root['kind'] }
              .transform_values(&:length).sort.to_h,
            'nonroot_irep_metadata_ids'=>@metadata_irep_references.select { |_, refs| !refs.empty? }.keys.sort,
            'nonroot_irep_metadata_kinds'=>@metadata_irep_references.values.flatten.group_by { |ref| ref['kind'] }
              .transform_values(&:length).sort.to_h,
            'child_producer_irep_count'=>@child_producer_edges.length,
            'child_producer_edge_count'=>@child_producer_edges.values.sum(&:length),
            'candidate_child_producer_edges'=>candidates.flat_map { |row| row['child_producer_edges'] }.uniq
              .sort_by { |edge| [edge['parent_irep'], edge['pc'], edge['child_index']] }
          },
          'source_profile'=>@source_profile || {'status'=>'NOT_AUTHENTICATED'},
          'accepted_reference'=>"exact {\"ref\": integer} targeting a catalog object",
          'eligible_closure_count'=>candidates.length,
          'eligible_closures'=>candidates,
          'eligible_object_ids'=>candidates.map { |row| row['object_id'] },
          'fallback_reasons'=>fallback
        }
      end
    end

    def self.analyze(snapshot)
      Inventory.new(snapshot).analyze
    end

    def self.candidate_object_ids(snapshot)
      analyze(snapshot).fetch('eligible_object_ids')
    end
  end
end
