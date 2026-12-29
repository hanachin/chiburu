# frozen_string_literal: true
require 'json'
require 'digest'
require 'prism'

module ChiburuPrototype
  class DefinedConstantLowering
    API_PREFIX = '__chiburu_defined_const_'
    CLASS_VARIABLE_API_PREFIX = '__chiburu_defined_cvar_'
    INSTANCE_VARIABLE_API_PREFIX = '__chiburu_defined_ivar_'
    CONSTANT_PATH_API_PREFIX = '__chiburu_defined_cpath_'
    METHOD_API_PREFIX = '__chiburu_defined_method_'
    SUPER_API_PREFIX = '__chiburu_defined_super_'

    class Visitor < Prism::Visitor
      attr_reader :replacements, :manifest

      def initialize(path, source)
        @path = path
        @source = source
        @replacements = []
        @manifest = []
        @method_scope_depth = 0
      end

      def visit_def_node(node)
        @method_scope_depth += 1
        super
      ensure
        @method_scope_depth -= 1
      end

      def visit_singleton_method_node(node)
        @method_scope_depth += 1
        super
      ensure
        @method_scope_depth -= 1
      end

      def visit_defined_node(node)
        target = node.value
        if target.is_a?(Prism::ClassVariableReadNode)
          record_operand(node, 'defined_class_variable', target.name.to_s, CLASS_VARIABLE_API_PREFIX, 'class_variable')
          return
        elsif target.is_a?(Prism::InstanceVariableReadNode)
          record_operand(node, 'defined_instance_variable', target.name.to_s, INSTANCE_VARIABLE_API_PREFIX, 'instance_variable')
          return
        elsif target.is_a?(Prism::ConstantPathNode)
          segments, absolute = constant_path_segments(target)
          path = (absolute ? '::' : '') + segments.join('::')
          record_operand(node, 'defined_constant_path', path, CONSTANT_PATH_API_PREFIX, 'constant_path')
          @manifest.last['segments'] = segments
          @manifest.last['absolute'] = absolute
          return
        elsif target.is_a?(Prism::CallNode)
          record_method_call(node, target)
          return
        elsif target.is_a?(Prism::ForwardingSuperNode)
          record_forwarding_super(node)
          return
        end
        unless target.is_a?(Prism::ConstantReadNode)
          kind = target ? target.class.name.split('::').last : 'missing-operand'
          raise ArgumentError, "#{@path}:#{node.location.start_line}:#{node.location.start_column}: defined? supports bare constants, pure constant paths, class variables, instance variables, method calls, and forwarding super (got #{kind})"
        end
        record_operand(node, 'defined_constant', target.name.to_s, API_PREFIX, 'constant')
      end

      private

      def constant_path_segments(node)
        segments = []
        current = node
        absolute = false
        while current.is_a?(Prism::ConstantPathNode)
          segments.unshift(current.name.to_s)
          parent = current.parent
          if parent.nil?
            absolute = true
            current = nil
          elsif parent.is_a?(Prism::ConstantReadNode)
            segments.unshift(parent.name.to_s)
            current = nil
          elsif parent.is_a?(Prism::ConstantPathNode)
            current = parent
          else
            kind = parent.class.name.split('::').last
            raise ArgumentError, "#{@path}:#{node.location.start_line}:#{node.location.start_column}: defined? constant paths require only constant names (got #{kind})"
          end
        end
        [segments, absolute]
      end

      def record_operand(node, kind, name, prefix, operand_key, replace: true)
        token = Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}:#{name}")[0, 12]
        api_name = "#{prefix}#{token}__"
        # `self` avoids resolving the guest-visible Host constant. Dispatch
        # recognizes this exact source-mapped callsite and unique selector.
        source = "(self.#{api_name}(#{JSON.generate(name)},#{JSON.generate(token)})"
        original = @source.b.byteslice(node.location.start_offset, node.location.end_offset - node.location.start_offset)
        # Keep following source lines aligned with CRuby's DBG positions.
        source += "\n" * original.count("\n") + ")"
        @replacements << [node.location.start_offset, node.location.end_offset, source] if replace
        @manifest << {
          'kind'=>kind, operand_key=>name, 'literal'=>true,
          'synthetic_name'=>api_name, 'token'=>token, 'source_path'=>@path,
          'line'=>node.location.start_line, 'column'=>node.location.start_column,
          'start_offset'=>node.location.start_offset, 'end_offset'=>node.location.end_offset,
          'original_sha256'=>nil
        }
        source
      end

      def record_method_call(node, target)
        if target.safe_navigation? || target.block || (target.arguments && !target.arguments.arguments.empty?)
          raise ArgumentError, "#{@path}:#{node.location.start_line}:#{node.location.start_column}: defined? method calls currently require no target arguments, block, or safe navigation"
        end
        receiver = target.receiver
        # A missing ivar and an ivar holding nil have different defined?
        # results. Guard the existing receiver thunk before evaluating it.
        if receiver.is_a?(Prism::InstanceVariableReadNode)
          guard = record_operand(receiver, 'defined_instance_variable', receiver.name.to_s,
                                 INSTANCE_VARIABLE_API_PREFIX, 'instance_variable', replace: false)
        end
        receiver_kind = case receiver
                        when nil then 'implicit'
                        when Prism::SelfNode then 'self'
                        when Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode then 'local'
                        when Prism::ConstantReadNode then 'constant'
                        when Prism::ConstantPathNode then 'constant_path'
                        else
                          kind = receiver.class.name.split('::').last
                          raise ArgumentError, "#{@path}:#{node.location.start_line}:#{node.location.start_column}: defined? method receiver supports self, local and instance variables, and pure constant paths (got #{kind})"
                        end
        segments = nil
        absolute = false
        if receiver.is_a?(Prism::ConstantReadNode)
          segments = [receiver.name.to_s]
        elsif receiver.is_a?(Prism::ConstantPathNode)
          segments, absolute = constant_path_segments(receiver)
        end
        token = Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}:#{target.name}")[0, 12]
        api_name = "#{METHOD_API_PREFIX}#{token}__"
        selector = target.name.to_s
        source = "(self.#{api_name}(#{JSON.generate(selector)},#{JSON.generate(token)},#{JSON.generate(receiver_kind)}"
        if receiver_kind == 'self'
          source += ',self)'
        elsif receiver_kind == 'local'
          value = @source.b.byteslice(receiver.location.start_offset, receiver.location.end_offset - receiver.location.start_offset)
          source += "){#{value}}"
        else
          source += ')'
        end
        original = @source.b.byteslice(node.location.start_offset, node.location.end_offset - node.location.start_offset)
        source += "\n" * original.count("\n") + ')'
        source = "(#{guard} && #{source})" if guard
        @replacements << [node.location.start_offset, node.location.end_offset, source]
        @manifest << {
          'kind'=>'defined_method_call', 'method'=>selector, 'receiver_kind'=>receiver_kind,
          'constant_segments'=>segments, 'absolute'=>absolute, 'literal'=>true,
          'synthetic_name'=>api_name, 'token'=>token, 'source_path'=>@path,
          'line'=>node.location.start_line, 'column'=>node.location.start_column,
          'start_offset'=>node.location.start_offset, 'end_offset'=>node.location.end_offset,
          'original_sha256'=>nil
        }
      end

      def record_forwarding_super(node)
        token = Digest::SHA256.hexdigest("#{@path}:#{node.location.start_offset}:forwarding-super")[0, 12]
        api_name = "#{SUPER_API_PREFIX}#{token}__"
        source = "(self.#{api_name}(#{JSON.generate(token)})"
        original = @source.b.byteslice(node.location.start_offset, node.location.end_offset - node.location.start_offset)
        source += "\n" * original.count("\n") + ")"
        @replacements << [node.location.start_offset, node.location.end_offset, source]
        @manifest << {
          'kind'=>'defined_forwarding_super', 'literal'=>true,
          'synthetic_name'=>api_name, 'token'=>token, 'method_scope'=>@method_scope_depth.positive?,
          'source_path'=>@path, 'line'=>node.location.start_line,
          'column'=>node.location.start_column, 'start_offset'=>node.location.start_offset,
          'end_offset'=>node.location.end_offset, 'original_sha256'=>nil
        }
      end
    end

    attr_reader :source, :manifest, :original_sha256, :transformed_sha256, :replacements

    def initialize(path, source)
      @path = File.expand_path(path)
      @source = source.dup.force_encoding(Encoding::UTF_8)
      result = Prism.parse(@source, filepath: @path)
      unless result.success?
        raise ArgumentError, "#{@path}: Ruby parse failed: #{result.errors.map(&:message).join('; ')}"
      end
      visitor = Visitor.new(@path, @source)
      visitor.visit(result.value)
      @replacements = visitor.replacements
      @manifest = visitor.manifest
      @original_sha256 = Digest::SHA256.hexdigest(@source.b)
      visitor.manifest.each { |row| row['original_sha256'] = @original_sha256 }
      binary_source = @source.b.dup
      visitor.replacements.sort_by(&:first).reverse_each do |start, finish, replacement|
        binary_source[start...finish] = replacement.b
      end
      @source = binary_source.force_encoding(Encoding::UTF_8)
      @transformed_sha256 = Digest::SHA256.hexdigest(@source.b)
    end
  end
end
