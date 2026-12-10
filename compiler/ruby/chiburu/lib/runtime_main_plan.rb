# frozen_string_literal: true
require_relative 'module_assembly_ir'

module ChiburuPrototype
  module ModuleIR
    # Construction-time ordering of owned fields and explicit late bindings.
    # Slots contain names only, never executable text or generator callbacks.
    class RuntimeMainPlan
      Slot=Struct.new(:name) do
        def initialize(name)
          raise Invalid,'symbolic runtime slot required' unless name.is_a?(Symbol)
          super(name)
          freeze
        end
      end
      NATIVE_SLOTS=%i[frame_transfer_unwind native_generic_vm_send native_collection_runtime_fields native_float_text_fields native_object_runtime_fields].freeze
      def initialize
        @entries=[];@declared={};@bindings={}
      end
      def slot(name)
        raise Invalid,"duplicate runtime slot #{name}" if @declared.key?(name)
        entry=Slot.new(name);@declared[name]=entry;@entries << entry
        self
      end
      def append_fields(fields)
        validate_fields(fields)
        @entries.concat(fields)
        self
      end
      def append_section(section)
        raise Invalid,'owned runtime section required' unless section.instance_of?(RuntimeSectionEmission) || section.instance_of?(RuntimeFieldSection)
        append_fields(section.checked_fields)
      end
      def bind(name,fields)
        raise Invalid,"undeclared runtime slot #{name}" unless @declared.key?(name)
        raise Invalid,"runtime slot already bound #{name}" if @bindings.key?(name)
        validate_fields(fields)
        @bindings[name]=fields.dup.freeze
        self
      end
      def capture(name)
        section=AssemblyCatalog.capture_section { yield }
        bind(name,section.checked_fields)
        section
      end
      def bind_native_slots(generator)
        @entries.grep(Slot).each do |entry|
          next unless NATIVE_SLOTS.include?(entry.name)
          capture(entry.name) { generator.public_send(entry.name) }
        end
        self
      end
      def slot_text(name)
        RuntimeSectionEmission.new(@bindings.fetch(name)).to_s
      end
      def template_text(interpreter:)
        raise Invalid,'typed interpreter template required' unless interpreter.instance_of?(VMInterpreter)
        writer=AssemblyWatWriter.new
        AssemblyCatalog.without_capture do
          @entries.map do |entry|
            if !entry.instance_of?(Slot)
              writer.write_field(entry)
            elsif @bindings.key?(entry.name)
              @bindings.fetch(entry.name).map { |field| writer.write_field(field) }.join("\n")
            elsif entry.name==:vm_interpreter
              VMInterpreterWatWriter.new.write(interpreter,id:'vm_exec_object_body')
            elsif native_slot?(entry.name)
              "{{#{entry.name}}}"
            else
              raise Invalid,"unbound immediate runtime slot #{entry.name}"
            end
          end.join("\n")
        end
      end
      def native_slot?(name) = NATIVE_SLOTS.include?(name)
      def fields
        missing=@declared.keys-@bindings.keys
        raise Invalid,"unbound runtime slots: #{missing.join(', ')}" unless missing.empty?
        @entries.flat_map { |entry| entry.instance_of?(Slot) ? @bindings.fetch(entry.name) : [entry] }.freeze
      end
      def manifest
        {'runtime_section_transport'=>'owned_fields','runtime_composition'=>'ordered_runtime_plan','legacy_producer_bridge'=>false,
          'runtime_plan_fields'=>fields.length,'late_native_slot_order'=>@entries.grep(Slot).map(&:name).select { |name| native_slot?(name) }.map(&:to_s)}
      end
      def self.shell
        plan=new.slot(:native_generic_vm_positional_count)
        %w[vm_steps vm_aot_calls vm_fallback_steps vm_depth].each do |id|
          global=Global.new(id:id,type:id=='vm_depth' ? :i32 : :i64,mutable:true,value:0)
          plan.append_fields([AssemblyField.new(:global,global,exports:["_#{id}"])])
        end
        %i[native_execution_vm_error native_generic_vm_string native_generic_vm_add native_generic_vm_array_add
           native_generic_vm_numeric_value native_generic_vm_compare native_object_shell_class native_object_shell_parent
           native_object_shell_lookup native_object_shell_constant native_object_shell_is_a native_object_shell_closure
           native_generic_vm_lexical native_generic_vm_lexical_block_given native_generic_vm_lexical_root
           native_generic_vm_cell native_generic_vm_upvar native_generic_vm_set_upvar native_execution_vm_enter
           native_execution_vm_keyword native_execution_vm_keywords_left frame_transfer_unwind native_generic_vm_name
           native_generic_vm_define_ivar native_generic_vm_instance native_generic_vm_send vm_interpreter
           native_generic_app_call native_execution_vm_optional_count native_object_shell_class_value
           native_generic_vm_array_fill_store native_generic_vm_array_new native_generic_vm_array_initialize
           native_generic_vm_array_builtin native_generic_vm_class_eq native_generic_vm_class_descendant
           native_generic_vm_array_change native_generic_vm_int_multiply native_generic_vm_scalar_compare
           native_generic_vm_enclosing_block native_generic_vm_string_compare].each { |name| plan.slot(name) }
        plan
      end
      private
      def validate_fields(fields)
        raise Invalid,'runtime plan requires structural assembly fields' unless fields.is_a?(Array) && fields.all? { |field| field.instance_of?(AssemblyField) }
      end
    end
  end
end
