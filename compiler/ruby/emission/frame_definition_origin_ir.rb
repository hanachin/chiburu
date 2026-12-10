# frozen_string_literal: true
require_relative '../chiburu/lib/module_assembly_ir'
require_relative 'scalar_instruction_validation_ir'

module ChiburuPrototype
  module FrameDefinitionOriginIR
    IR = ModuleIR
    CLASSES = [IR::IREPFrame, IR::IREPBody, IR::IREPControl, IR::IREPFlow,
      IR::IREPFlow::Node, IR::IREPValue, IR::IREPValue::Expression, IR::IREPEnter,
      IR::IREPSend, IR::IREPStorage, IR::IREPRuntime, IR::SourceSite,
      IR::RuntimeFailure, IR::IREPOperand, IR::Ref, IR::Instruction, IR::Function].freeze
    SOURCES = ObjectSpace::WeakMap.new
    IMMUTABLE = ObjectSpace::WeakMap.new
    private_constant :SOURCES, :IMMUTABLE
    module_function

    # Inspect existing input objects once; do not lower another function or
    # construct a serialized copy. A frozen outer frame alone is insufficient.
    def deep_immutable?(root)
      pending = [root]
      seen = {}.compare_by_identity
      until pending.empty?
        item = pending.pop
        next if item.nil? || item.equal?(true) || item.equal?(false) ||
          item.instance_of?(Integer) || item.instance_of?(Symbol)
        next if seen[item]
        seen[item] = true
        return false unless item.frozen? && item.singleton_methods.empty?
        case item
        when String
          return false unless item.instance_of?(String)
        when Array, Hash
          return false unless item.instance_of?(Array) || item.instance_of?(Hash)
          if item.instance_of?(Hash)
            return false unless item.default_proc.nil?
            pending << item.default
          end
          next if IR::IMMUTABLE_COPIES[item]
          if item.instance_of?(Array)
            item.each { |child| pending << child }
          else
            item.each_pair { |key, child| pending << key << child }
          end
        else
          return false unless CLASSES.include?(item.class)
          item.each { |child| pending << child } if item.instance_of?(IR::IREPFlow::Node)
          unless item.instance_of?(IR::IREPFlow::Node)
            item.private_methods(false).each do |name|
              return false unless item.method(name).owner.equal?(item.class.instance_method(name).owner)
            end
          end
          item.instance_variables.each { |name| pending << item.instance_variable_get(name) }
        end
      end
      true
    rescue NameError
      false
    end

    def remember(frame, result)
      return unless frame.instance_of?(IR::IREPFrame) && result.instance_of?(IR::Function)
      return unless IMMUTABLE[frame] || deep_immutable?(frame)
      IMMUTABLE[frame] = true
      SOURCES[result] = frame
    end
    private_class_method :remember

    def built_from?(frame, result, id:)
      frame.instance_of?(IR::IREPFrame) && result.instance_of?(IR::Function) &&
        SOURCES[result].equal?(frame) && result.id == id && IMMUTABLE[frame]
    end

    def rebuild(field)
      previous = Thread.current[IR::AssemblyRenderSession::KEY]
      Thread.current[IR::AssemblyRenderSession::KEY] = nil
      field.build_definition
    ensure
      Thread.current[IR::AssemblyRenderSession::KEY] = previous
    end

    module Builder
      private
      def build_function(id:)
        result = super
        FrameDefinitionOriginIR.send(:remember, self, result)
        result
      end
    end

    # Constants used by lowering are dependencies too. All data constants must
    # be immutable or compared with a small owned copy; class replacement,
    # invalidates the provenance gate.
    ROOT_NAMES = [:TYPES, *CLASSES.map { |klass| klass.name.split('::')[2].to_sym }].uniq.freeze
    CONSTANTS = (ROOT_NAMES.map { |name| [IR, name, IR.const_get(name, false)] } +
      CLASSES.flat_map { |klass| klass.constants(false).map { |name| [klass, name, klass.const_get(name, false)] } }).map do |owner, name, value|
      snapshot = value.is_a?(Module) || deep_immutable?(value) ? nil : IR.freeze_copy(value)
      [owner, name, value, snapshot].freeze
    end.freeze

    NODE_METHODS = %i[initialize op arguments children bodies results each].to_h do |name|
      [name, IR::IREPFlow::Node.instance_method(name)]
    end.freeze

    def validate_constants!
      unless NODE_METHODS.all? { |name, method| IR::IREPFlow::Node.instance_method(name) == method }
        raise NativeRuntimeEdgeAudit::AuditRejected, 'frame node implementation changed'
      end
      unless CONSTANTS.all? { |owner, name, value, snapshot| owner.const_defined?(name, false) && owner.const_get(name, false).equal?(value) && (!snapshot || value == snapshot) }
        raise NativeRuntimeEdgeAudit::AuditRejected, 'frame lowering constant changed'
      end
      true
    end
  end
  ModuleIR::IREPFrame.prepend(FrameDefinitionOriginIR::Builder)
end
