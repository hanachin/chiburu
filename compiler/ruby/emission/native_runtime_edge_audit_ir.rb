# frozen_string_literal: true
require_relative 'irep_lowering_ir'
require_relative 'flow_lowering_ir'
require_relative '../chiburu/lib/native_runtime_edge_audit'
require_relative '../chiburu/lib/host_entry_assembly_ir'
require_relative '../chiburu/lib/function_analysis_ir'
require_relative 'function_equality_ir'
require_relative 'definition_origin_ir'
require_relative 'frame_definition_origin_ir'
require_relative 'typed_audit_projection_ir'
require_relative 'typed_function_output_ir'

module ChiburuPrototype
  # Analysis consumes the owned module structure. The String is retained only
  # as the final-output identity and for source-compatible native site labels.
  # No report, caller-supplied AST, or serialized receipt can issue evidence.
  module NativeRuntimeEdgeAuditIR
    SLOT = :chiburu_native_runtime_edge_audit_ir
    ADAPTERS = []
    TARGETS = []
    INDEXES = ObjectSpace::WeakMap.new
    Node = NativeRuntimeEdgeAudit::Analyzer::Node
    Span = NativeRuntimeEdgeAudit::Span
    CallRef = NativeRuntimeEdgeAudit::CallRef
    TYPED_PROJECTION_CLASSES = [TypedAuditProjectionIR::Census, TypedAuditProjectionIR::Engine].freeze
    TYPED_OUTPUT_BINDINGS = [TypedFunctionOutputIR,TypedFunctionOutputIR::Writer,FrameDefinitionOriginIR].freeze
    module_function

    def index_for(wat)
      supported = wat.instance_of?(ModuleIR::AssemblyEmission) ||
        (defined?(HostCodecIR::Emission) && wat.instance_of?(HostCodecIR::Emission))
      return nil unless supported
      assembly = wat.checked_assembly
      cache = defined?(AuditAnalysisCache) && Thread.current[AuditAnalysisCache::SLOT]
      if cache && wat.frozen?
        return cache.fetch_ir_index(wat, assembly, adapters: adapter_binding) { Index.new(wat, assembly) }
      end
      cached = INDEXES[wat]
      return cached if cached && cached.assembly.equal?(assembly)
      index = Index.new(wat, assembly)
      INDEXES[wat] = index if wat.frozen?
      index
    end

    def within
      previous = Thread.current[SLOT]
      Thread.current[SLOT] = true
      yield
    ensure
      Thread.current[SLOT] = previous
    end

    def audit_generator(generator, entry_contract: 'raw')
      within { NativeRuntimeEdgeAudit.audit_generator(generator, entry_contract: entry_contract) }
    end

    # Each adapter binds both its disk source and the exact loaded methods.
    # Register only source-owned modules during require, never report flags.
    def bind_adapter(mod, path:)
      path = File.expand_path(path)
      methods = (mod.instance_methods(false) + mod.private_instance_methods(false)).uniq.sort.map { |name| [name, mod.instance_method(name)].freeze }
      singletons = mod.singleton_methods(false).sort.map { |name| [name, mod.method(name)].freeze }
      entries = methods.map(&:last) + singletons.map(&:last)
      unless entries.all? { |method| method.source_location && File.expand_path(method.source_location.first) == path }
        raise NativeRuntimeEdgeAudit::AuditRejected, 'IR adapter contains a foreign implementation'
      end
      ADAPTERS << [mod, path.freeze, Digest::SHA256.file(path).hexdigest.freeze, methods.freeze, singletons.freeze].freeze
      true
    end

    def adapter_binding
      FrameDefinitionOriginIR.validate_constants!
      unless [TypedFunctionOutputIR,TypedFunctionOutputIR::Writer,FrameDefinitionOriginIR]==TYPED_OUTPUT_BINDINGS &&
          TypedFunctionOutputIR::FRAME_ORIGIN.equal?(FrameDefinitionOriginIR)
        raise NativeRuntimeEdgeAudit::AuditRejected,'typed output implementation binding changed'
      end
      unless [TypedAuditProjectionIR::Census, TypedAuditProjectionIR::Engine] == TYPED_PROJECTION_CLASSES
        raise NativeRuntimeEdgeAudit::AuditRejected, 'typed projection class binding changed'
      end
      bindings = ADAPTERS.map do |entry|
        mod, path, digest, methods, singletons = entry
        raise NativeRuntimeEdgeAudit::AuditRejected, 'IR analysis adapter source changed' unless Digest::SHA256.file(path).hexdigest == digest
        names = (mod.instance_methods(false) + mod.private_instance_methods(false)).uniq.sort
        raise NativeRuntimeEdgeAudit::AuditRejected, 'IR analysis adapter method inventory changed' unless names == methods.map(&:first) && mod.singleton_methods(false).sort == singletons.map(&:first)
        raise NativeRuntimeEdgeAudit::AuditRejected, 'IR analysis adapter implementation changed' unless methods.all? { |name, method| mod.instance_method(name) == method } && singletons.all? { |name, method| mod.method(name) == method }
        entry
      end
      TARGETS.each do |target, singleton, expected|
        current = target_methods(target, singleton)
        raise NativeRuntimeEdgeAudit::AuditRejected, 'IR consumer dispatch chain changed' unless current == expected
      end
      [bindings.freeze, TARGETS.dup.freeze].freeze
    end

    def target_methods(target, singleton)
      lookup = singleton ? target.singleton_class : target
      boundary = singleton ? lookup.superclass : Object
      owners = lookup.ancestors.reject { |owner| boundary.ancestors.include?(owner) }
      names = owners.flat_map do |owner|
        owner.instance_methods(false) + owner.private_instance_methods(false) + owner.protected_instance_methods(false)
      end.uniq.sort
      names.map do |name|
        method = singleton ? target.method(name) : target.instance_method(name)
        chain = []
        while method
          chain << method
          method = method.super_method
        end
        [name, chain.freeze].freeze
      end.freeze
    end

    def bind_target(target, singleton: false)
      TARGETS << [target, singleton, target_methods(target, singleton)].freeze
      true
    end

    def seal!
      ADAPTERS.freeze
      TARGETS.freeze
      true
    end

    class Index
      ORDINAL_BASE = 1 << 62
      attr_reader :assembly, :spans, :calls, :wat, :function_texts
      def initialize(wat, assembly)
        NativeRuntimeEdgeAuditIR.adapter_binding
        @wat, @assembly = wat, assembly
        @functions, @function_texts, @nodes, @texts = {}, {}, {}, {}
        @spans, @calls = [], []
        @ordinal = 0
        @mnemonics = {}
        # These tables belong to this immutable assembly only. They contain
        # formatting/signature facts, never snapshot or reachability proofs.
        @stack_effects, @call_effects, @control_effects, @return_effects = {}, {}, {}, {}
        @local_names, @reference_names = {}, {}
        @projected_functions, @projected_arguments, @projection_cache = {}, {}, {}
        @projection_stats = {'projected_functions'=>0, 'full_function_fallbacks'=>0, 'finite_argument_reads'=>0}
        @definitions = assembly.definitions.to_h { |item| [[item.kind, item.id], item] }
        assembly.definitions.each do |item|
          identifier!(item.id)
          item.each_instruction { |instruction| instruction.arguments.each { |ref| identifier!(ref.id) if ModuleIR::Ref===ref } } if item.instance_of?(ModuleIR::Function)
        end
        layout = if wat.respond_to?(:field_layout)
          wat.field_layout
        else
          cursor = "(module\n".bytesize
          writer = ModuleIR::AssemblyWatWriter.new
          assembly.fields.map do |field|
            text = writer.write_field(field)
            row = [field, cursor, text]
            cursor += text.bytesize + 1
            row
          end
        end
        layout.each do |field, start, text|
          function = field.definition
          validate_native_identifiers(field.value) if field.style == :native
          # AssemblyField permits a separate definition argument. It must not
          # turn a different emitted body into trusted analysis instructions.
          rebuilt = if DefinitionOriginIR.owned_definition?(field)
            function
          elsif field.style == :frame
            FrameDefinitionOriginIR.rebuild(field)
          else
            field.build_definition
          end
          same = function.class.equal?(rebuilt.class) && function.kind == rebuilt.kind && function.id == rebuilt.id
          same &&= if function.instance_of?(ModuleIR::Function) && !function.import && !rebuilt.import
            function.equal?(rebuilt) || FunctionEqualityIR.equal?(function, rebuilt)
          else
            function.record == rebuilt.record
          end
          unless same
            raise NativeRuntimeEdgeAudit::AuditRejected, 'assembly definition differs from emitted structural field'
          end
          next unless function.instance_of?(ModuleIR::Function) && !function.import
          owner = field.style == :native && function.id.start_with?('__native_export_') ? "@anonymous:#{start}" : "$#{function.id}"
          @spans << Span.new(start: start, finish: start + text.bytesize, name: owner).freeze
          @function_texts[owner] = text.freeze
          @current_owner = owner
          @functions[owner] = if field.style == :native
            native_function(field.value, start, text)
          elsif field.style == :shared
            shared_function(field.value)
          elsif owner.match?(/\A\$vm_aot_\d+\z/) && !parameter_witness?(function)
            typed_census(function)
          elsif owner.match?(/\A\$vm_aot_\d+\z/)
            typed_projection(function)
          else
            typed_function(function)
          end
        end
        @current_owner = nil
        @calls.sort_by! { |row| [row.fetch(:function_order), row.fetch(:order)] }
        @calls.each(&:freeze)
        @functions.freeze; @function_texts.freeze; @spans.freeze; @calls.freeze
        @nodes.freeze; @texts.freeze
        freeze
      end

      def functions
        @projection_cache[:function_table] ||= @functions.to_h { |name, node| [name, function_ast(name)] }.freeze
      end
      def function_ast(name)
        record = @projected_functions[name]
        record ? full_projection(record).fetch(:root) : @functions[name]
      end
      def projection_stats = @projection_stats.dup.freeze
      def argument_values(offset, index)
        return nil unless projected_call?(offset)
        record = projection_at(offset)
        projections = (@projection_cache[:arguments] ||= {})
        projection = projections[record[:owner]] ||= TypedAuditProjectionIR::Engine.new(record[:function],
          ordinal:record[:before], effect:method(:stack_effect))
        unless projection.ordinal == record[:after]
          raise NativeRuntimeEdgeAudit::AuditRejected, 'typed argument projection ordinal mismatch'
        end
        values = projection.arguments.fetch(offset - ORDINAL_BASE)[index]
        return nil if values.nil?
        @projection_stats['finite_argument_reads'] += 1
        Set.new(Array(values))
      end
      def projected_call?(offset) = @projected_arguments.key?(offset)
      def call_at(offset)
        row = @calls.find { |item| item.fetch(:node).start == offset }
        return row unless row && projected_call?(offset)
        row.merge(node:full_call_node(offset)).freeze
      end
      def full_call_node(offset)
        record = projection_at(offset)
        raise NativeRuntimeEdgeAudit::AuditRejected, 'missing typed call origin' unless record
        full_projection(record).fetch(:index).expression_at(offset)
      end
      def expression_at(offset)
        record = projection_at(offset)
        return full_projection(record).fetch(:index).expression_at(offset) if record
        @nodes.fetch(offset) do
          raise NativeRuntimeEdgeAudit::AuditRejected, 'IR expression location is unavailable'
        end
      end
      def text(node)
        if projected_call?(node.start)
          actual = full_call_node(node.start)
          return text(actual) unless actual.equal?(node)
        end
        unless @texts.key?(node.object_id)
          record = projection_at(node.start)
          return full_projection(record).fetch(:index).text(node) if record
        end
        value = @texts.fetch(node.object_id)
        return value if value.is_a?(String)
        return ModuleIR::NativeFoldedRecipeIR::Writer.node(value) if value.is_a?(Hash)
        '(' + node.children.map { |child| child.is_a?(Node) ? text(child) : child.to_s }.join(' ') + ')'
      end
      def owner_at(offset)
        row = call_at(offset)
        return @spans.find { |span| span.name == row.fetch(:owner) } if row
        @spans.find { |span| span.start <= offset && offset < span.finish }
      end
      def location_unit(offset) = offset >= ORDINAL_BASE ? 'structural_node_ordinal' : 'wat_byte_offset'

      private

      def projection_at(offset)
        return nil unless offset.is_a?(Integer) && offset > ORDINAL_BASE
        @projected_functions.each_value.find { |row| offset > ORDINAL_BASE + row[:before] && offset <= ORDINAL_BASE + row[:after] }
      end
      def full_projection(record)
        @projection_cache[record[:owner]] ||= begin
          reader = self.class.allocate
          {nodes:{}, texts:{}, calls:[], spans:Array.new(record[:order]), ordinal:record[:before],
            mnemonics:{}, stack_effects:{}, call_effects:{}, control_effects:{}, return_effects:{},
            local_names:{}, reference_names:{}, definitions:@definitions, current_owner:record[:owner],
            projected_functions:{}, projected_arguments:{}, projection_cache:{}}.each do |name, value|
            reader.instance_variable_set('@' + name.to_s, value)
          end
          root = reader.send(:typed_function, record[:function])
          unless reader.instance_variable_get(:@ordinal) == record[:after]
            raise NativeRuntimeEdgeAudit::AuditRejected, 'typed projection ordinal mismatch'
          end
          @projection_stats['full_function_fallbacks'] += 1
          {index:reader, root:root}.freeze
        end
      end
      def typed_projection(function)
        before = @ordinal
        projection = TypedAuditProjectionIR::Census.new(function, ordinal:before, effect:method(:stack_effect))
        projection.calls.each do |instruction, ordinal|
          opcode = instruction.op.to_s
          operands = instruction.arguments.map { |ref| "$#{ref.id}" }
          node = Node.new(start:ORDINAL_BASE + ordinal, finish:ORDINAL_BASE + ordinal, children:[opcode, *operands])
          remember(node, nil)
          register_call(node, [], node.start)
          @projected_arguments[node.start] = true
        end
        @ordinal = projection.ordinal
        @projected_functions[@current_owner] = {function:function, owner:@current_owner,
          before:before, after:@ordinal, order:@spans.length}.freeze
        @projection_stats['projected_functions'] += 1
        remember(Node.new(start:ORDINAL_BASE + @ordinal, finish:ORDINAL_BASE + @ordinal,
          children:['func', @current_owner]), nil)
      end

      def identifier!(name)
        unless name.is_a?(String) && /\A[^\s()";\\]+\z/n.match?(name.b)
          raise NativeRuntimeEdgeAudit::AuditRejected, 'IR identifier is outside the single-token emission grammar'
        end
      end

      def validate_native_identifiers(field)
        identifier!(field.fetch('id'))
        return unless field.fetch('kind') == 'function'
        (field.fetch('params') + field.fetch('locals')).each { |name, _type| identifier!(name) unless name.nil? }
        visit = lambda do |nodes|
          nodes.each do |node|
            case node.fetch('op').to_s
            when 'local_get','local_set','local_tee','br','br_if','br_table','call','global_get','global_set','block','loop','if'
              node.fetch('arguments', []).each { |arg| identifier!(arg) unless arg.is_a?(Integer) || arg.nil? }
            end
            visit.call(node.fetch('children', []))
            node.fetch('bodies', []).each { |body| visit.call(body) }
          end
        end
        visit.call(field.fetch('body'))
      end

      def remember(node, text)
        node.children.freeze
        node.freeze
        @nodes[node.start] = node
        @texts[node.object_id] = text&.freeze
        node
      end
      def synthetic(children)
        @ordinal += 1
        node = Node.new(start: ORDINAL_BASE + @ordinal, finish: ORDINAL_BASE + @ordinal, children: children)
        remember(node, nil)
      end
      def register_call(node, ancestors, order)
        opcode = node.children.first
        return unless opcode == 'call' || opcode == 'return_call' || opcode == 'call_indirect' || opcode == 'return_call_indirect' || opcode == 'call_ref' || opcode == 'return_call_ref'
        callee = %w[call return_call].include?(opcode) ? node.children[1] : opcode
        @calls << {owner: @current_owner, callee: callee, node: node, ancestors: ancestors.freeze,
          function_order: @spans.length, order: order, location_unit: location_unit(node.start)}
      end

      def native_function(field, start, text)
        body = field.fetch('body')
        @native_layout = native_layout(body)
        body_size = body.sum { |record| @native_layout.fetch(record)[0] } + [body.length - 1, 0].max
        cursor = start + text.bytesize - body_size - 1
        headers = [['param', field.fetch('params')], ['local', field.fetch('locals')]].flat_map do |kind, pairs|
          pairs.map { |name, type| synthetic([kind, *[name && "$#{name}", type.to_s].compact]) }
        end
        headers.insert(field.fetch('params').length, synthetic(['result', *field.fetch('results')])) unless field.fetch('results').empty?
        children = ['func', @current_owner, *headers]
        root = Node.new(start: start, finish: start + text.bytesize, children: children)
        body.each do |record|
          node = native_node(record, cursor, [root])
          children << node
          cursor = node.finish + 1
        end
        remember(root, text)
      ensure
        @native_layout = nil
      end

      # Compute byte spans once, bottom-up. Serializing each complete subtree
      # here was quadratic on nested native control flow. Only empty shells
      # use the canonical writer; byte offsets and original text remain exact.
      def native_layout(roots)
        layout = {}.compare_by_identity
        pending = roots.reverse.map { |record| [record, false] }
        until pending.empty?
          record, ready = pending.pop
          next if layout.key?(record)
          children = record.fetch('children', [])
          bodies = record.fetch('bodies', [])
          unless ready
            pending << [record, true]
            (children + bodies.flatten(1)).reverse_each { |child| pending << [child, false] unless layout.key?(child) }
            next
          end
          shell_size = native_shell_size(record)
          size = shell_size + children.sum { |child| 1 + layout.fetch(child)[0] }
          flat = %w[block loop].include?(record.fetch('op').to_s)
          bodies.each do |body|
            sequence = body.sum { |child| layout.fetch(child)[0] } + [body.length - 1, 0].max
            size += 1 + sequence + (flat ? 0 : 7) # '(then ' or '(else ', plus ')'.
          end
          layout[record] = [size, shell_size - 1].freeze
        end
        layout.freeze
      end

      # Empty-shell byte length depends on these three immutable values only.
      # Keep the cache within this exact Index, not across compiler contexts.
      def native_shell_size(record)
        opcode=record.fetch('op')
        arguments=record.fetch('arguments',ModuleIR::EMPTY_ARRAY)
        results=record.fetch('results',ModuleIR::EMPTY_ARRAY)
        reusable=record.instance_of?(Hash) && record.frozen? && record.singleton_methods.empty? &&
          (opcode.instance_of?(Symbol) || (opcode.instance_of?(String) && opcode.frozen? && opcode.singleton_methods.empty?)) &&
          [arguments,results].all? do |items|
          items.instance_of?(Array) && items.frozen? && items.singleton_methods.empty? && items.all? do |value|
            case value
            when Integer,Symbol,NilClass,TrueClass,FalseClass then true
            when String then value.instance_of?(String) && value.frozen? && value.singleton_methods.empty?
            else false
            end
          end
        end
        key=[opcode.to_sym,arguments,results] if reusable
        sizes=(@native_shell_sizes ||= {})
        return sizes[key] if reusable && sizes.key?(key)
        size=ModuleIR::NativeFoldedRecipeIR::Writer.node(record.merge('children'=>[], 'bodies'=>[])).bytesize
        sizes[key]=size if reusable
        size
      end

      def native_node(record, start, ancestors)
        writer = ModuleIR::NativeFoldedRecipeIR::Writer
        size, prefix_size = @native_layout.fetch(record)
        op = record.fetch('op').to_sym
        # Native recipes own the operand tree. Derive the emitted prefix by
        # serializing its empty structural shell, never by tokenizing text.
        opcode = case op
          when :f32_bits then 'f32.const'
          when :f64_bits then 'f64.const'
          when :br_if, :br_table, :call_indirect, :return_call then op.to_s
          else op.to_s.sub('_', '.')
          end
        arguments = record.fetch('arguments', []).map do |value|
          case op
          when :local_get, :local_set, :local_tee, :br, :br_if, :br_table then value.is_a?(Integer) ? value.to_s : "$#{value}"
          when :call, :global_get, :global_set then "$#{value}"
          when :block, :loop, :if then value && "$#{value}"
          else value.to_s
          end
        end.compact
        if ModuleIR::Instruction::MEMORY.key?(op)
          offset, alignment = record.fetch('arguments')
          arguments = []
          arguments << "offset=#{offset}" unless offset.zero?
          arguments << "align=#{alignment}" unless alignment == ModuleIR::Instruction::MEMORY.fetch(op)[1]
        end
        children = [opcode, *arguments]
        children << synthetic(['result', *record.fetch('results')]) unless record.fetch('results', []).empty?
        node = Node.new(start: start, finish: start + size, children: children)
        cursor = start + prefix_size
        record.fetch('children', []).each do |child|
          child_node = native_node(child, cursor + 1, ancestors + [node])
          children << child_node
          cursor = child_node.finish
        end
        record.fetch('bodies', []).each_with_index do |body, number|
          cursor += 1
          if %i[block loop].include?(op)
            body.each_with_index do |child, index|
              child_node = native_node(child, cursor, ancestors + [node])
              children << child_node
              cursor = child_node.finish + (index == body.length - 1 ? 0 : 1)
            end
          else
            kind = number.zero? ? 'then' : 'else'
            branch = Node.new(start: cursor, finish: nil, children: [kind])
            cursor += kind.bytesize + 2
            body.each_with_index do |child, index|
              child_node = native_node(child, cursor, ancestors + [node, branch])
              branch.children << child_node
              cursor = child_node.finish + (index == body.length - 1 ? 0 : 1)
            end
            branch.finish = cursor + 1
            remember(branch, nil)
            children << branch
            cursor = branch.finish
          end
        end
        remember(node, record)
        register_call(node, ancestors, start)
        node
      end

      # Generated functions have typed stack instructions. Their positions are
      # explicitly instruction ordinals, never fabricated WAT byte offsets.
      def parameter_witness?(function)
        found = false
        function.each_instruction do |instruction|
          next unless instruction.op == :call
          found ||= NativeRuntimeEdgeAudit::Analyzer::PARAMETER_WITNESS_CALLEES.include?("$#{instruction.arguments.first.id}")
        end
        found
      end

      # Shared helpers already retain their folded expression tree and named
      # locals. Preserve that structure instead of rebuilding it from a stack
      # sequence, which loses the source identities used by producer contracts.
      def shared_function(helper)
        headers = helper.params.map { |name, type| synthetic(['param', "$#{name}", type.to_s]) }
        headers << synthetic(['result', *helper.results.map(&:to_s)]) unless helper.results.empty?
        headers.concat(helper.locals.map { |name, type| synthetic(['local', "$#{name}", type.to_s]) })
        synthetic(['func', @current_owner, *headers, *helper.nodes.map { |node| shared_node(node) }])
      end

      def shared_node(value)
        op = value.op
        mnemonic = op == :br_if ? 'br_if' : op.to_s.sub('_', '.')
        arguments = case op
        when :local_get, :local_set, :br, :br_if, :loop, :block
          value.arguments.map { |name| identifier!(name.to_s); "$#{name}" }
        when :call, :global_get, :global_set
          value.arguments.map { |ref| "$#{ref.id}" }
        when *ModuleIR::Instruction::MEMORY.keys
          value.arguments.first.zero? ? [] : ["offset=#{value.arguments.first}"]
        else value.arguments.map(&:to_s)
        end
        children = [mnemonic, *arguments]
        children << synthetic(['result', *value.results.map(&:to_s)]) unless value.results.empty?
        children.concat(value.children.map { |child| shared_node(child) })
        value.bodies.each_with_index do |body, index|
          nodes = body.map { |child| shared_node(child) }
          if %i[loop block].include?(op)
            children.concat(nodes)
          else
            children << synthetic([index.zero? ? 'then' : 'else', *nodes])
          end
        end
        node = synthetic(children)
        register_call(node, [], node.start)
        node
      end

      def typed_census(function)
        # AOT bodies without parameter-provenance witnesses need only their
        # direct/indirect call inventory. Do not expand their entire value DAG.
        function.each_instruction do |instruction|
          op=instruction.op
          next unless op==:call || op==:call_indirect
          operands = instruction.arguments.map { |ref| "$#{ref.id}" }
          node = synthetic([instruction.op.to_s, *operands])
          register_call(node, [], node.start)
        end
        synthetic(['func', @current_owner])
      end

      def typed_function(function)
        headers = function.params.each_with_index.map { |type, n| synthetic(['param', "$local#{n}", type.to_s]) }
        headers << synthetic(['result', *function.results.map(&:to_s)]) unless function.results.empty?
        locals = function.locals.each_with_index.map { |type, n| synthetic(['local', "$local#{n + function.params.length}", type.to_s]) }
        root = synthetic(['func', @current_owner, *headers, *locals, *typed_sequence(function.body, function, [])])
        root
      end

      def typed_sequence(body, function, ancestors)
        # Explicit continuation frames preserve depth-first ordinal/call order
        # without using the Ruby/C stack for nested Wasm control bodies.
        frame = ->(items) { {body: items, pc: 0, stack: [], statements: [], pending: nil} }
        frames = [frame.call(body)]
        until frames.empty?
          current = frames.last
          pending = current[:pending]
          if pending
            instruction = pending[:instruction]
            if pending[:next_branch] < instruction.bodies.length
              branch = instruction.bodies[pending[:next_branch]]
              pending[:next_branch] += 1
              frames << frame.call(branch)
              next
            end
            op, outputs = instruction.op, pending[:outputs]
            node = synthetic(pending[:children].concat(pending[:branches]))
            current[:pending] = nil
          elsif current[:pc] == current[:body].length
            # Synthetic nodes have unique ordinals; identity is their equality
            # here. Avoid recursively hashing a deeply nested Node's children.
            result = current[:statements] + current[:stack].uniq(&:object_id)
            frames.pop
            return result if frames.empty?
            parent = frames.last[:pending]
            if parent[:instruction].op == :if
              branch = parent[:next_branch] == 1 ? 'then' : 'else'
              parent[:branches] << synthetic([branch, *result])
            else
              parent[:branches].concat(result)
            end
            next
          else
            instruction = current[:body][current[:pc]]
            current[:pc] += 1
            op = instruction.op
            inputs, outputs = stack_effect(instruction, function)
            mnemonic = (@mnemonics[op] ||= (%i[call_indirect br_if br_table].include?(op) ? op.to_s : op.to_s.sub('_', '.')).freeze)
            children = [mnemonic]
            control = ModuleIR::Instruction::CONTROL.include?(op)
            unless control
              if op == :local_get || op == :local_set || op == :local_tee
                index = instruction.arguments.first
                children << (@local_names[index] ||= "$local#{index}".freeze)
              else
                instruction.arguments.each do |arg|
                  children << if arg.instance_of?(ModuleIR::Ref)
                    @reference_names[arg.id] ||= "$#{arg.id}".freeze
                  else
                    arg.to_s
                  end
                end
              end
            end
            stack = current[:stack]
            if inputs == 1
              children << (stack.empty? ? synthetic(['unknown']) : stack.pop)
            elsif inputs > 1
              actual = [inputs, stack.length].min
              args = stack.pop(actual)
              (inputs - actual).times { children << synthetic(['unknown']) }
              children.concat(args)
            end
            if control
              current[:pending] = {instruction: instruction, outputs: outputs,
                children: children, branches: [], next_branch: 0}
              next
            end
            node = synthetic(children)
          end
          register_call(node, ancestors, node.start)
          if outputs.positive?
            outputs.times { current[:stack] << node }
          else
            current[:statements] << node
          end
          current[:stack].clear if %i[return br br_table unreachable].include?(op)
        end
      end

      def stack_effect(instruction, function)
        op = instruction.op
        if ModuleIR::Instruction::CONTROL.include?(op)
          effects = (@control_effects[op] ||= {})
          return effects[instruction.results.length] ||= [op == :if ? 1 : 0, instruction.results.length].freeze
        end
        if op == :call || op == :call_indirect
          ref = instruction.arguments.first
          kinds = (@call_effects[op] ||= {})
          targets = (kinds[ref.kind] ||= {})
          return targets[ref.id] ||= begin
            target = @definitions.fetch([ref.kind, ref.id])
            [target.params.length + (op == :call_indirect ? 1 : 0), target.results.length].freeze
          end
        end
        if op == :return
          return @return_effects[function.results.length] ||= [function.results.length, 0].freeze
        end
        @stack_effects[op] ||= static_stack_effect(op).freeze
      end

      def static_stack_effect(op)
        return [0, 1] if ModuleIR::Instruction::FLOAT_BITS.include?(op)
        return [ModuleIR::Instruction::MEMORY.fetch(op)[2] == :store ? 2 : 1, ModuleIR::Instruction::MEMORY.fetch(op)[2] == :store ? 0 : 1] if ModuleIR::Instruction::MEMORY.key?(op)
        return [3, 0] if ModuleIR::Instruction::BULK_MEMORY.include?(op)
        return [1, 1] if ModuleIR::Instruction::CONVERSIONS.key?(op)
        if ModuleIR::Instruction::NUMERIC.include?(op)
          operation = op.to_s.split('_', 2).last
          return [0, 1] if operation == 'const'
          return [%w[eqz clz ctz popcnt abs neg ceil floor trunc nearest sqrt].include?(operation) ? 1 : 2, 1]
        end
        case op
        when :local_get, :global_get, :memory_size, :data_address then [0, 1]
        when :local_set, :global_set, :drop then [1, 0]
        when :local_tee, :memory_grow then [1, 1]
        when :select then [3, 1]
        when :br_if, :br_table then [1, 0]
        else [0, 0]
        end
      end
    end

    # Only selector-expression presentation uses this facade. All discovery,
    # ancestry, parameter, assignment and call facts come from the IR index.
    class CodeView
      def initialize(index) = @index = index
      def byteslice(start, length)
        node = @index.expression_at(start)
        @index.text(node)
      rescue NativeRuntimeEdgeAudit::AuditRejected
        @index.wat.byteslice(start, length)
      end
    end

    module AnalyzerAdapter
      def initialize(wat, symbol_ids)
        @ir_index = NativeRuntimeEdgeAuditIR.index_for(wat)
        return super unless @ir_index
        raise NativeRuntimeEdgeAudit::AuditRejected, 'symbol table must be an in-process Hash' unless symbol_ids.is_a?(Hash)
        @raw = wat.b.freeze
        @wat_sha256 = Digest::SHA256.hexdigest(@raw).freeze
        @symbol_ids = validate_symbol_ids(symbol_ids)
        @id_names = @symbol_ids.to_h { |name, id| [id, name] }
        @code = CodeView.new(@ir_index)
        @spans = @ir_index.spans
        @spans_by_name = @spans.to_h { |span| [span.name, span] }
        @starts = @spans.map(&:start)
        @function_sha256_cache = {}
        @calls = []
        @calls_by_callee = Hash.new { |hash, key| hash[key] = [] }
        @function_ast_cache = {}
        @native_rows = []
        @aot_rows_digest = Digest::SHA256.new
        @aot_edge_counts = Hash.new(0)
        @aot_callsite_count = 0
        @all_target_counts = Hash.new(0)
        @indirect_rows = []
        @unsupported_call_syntax_rows = []
        @covered_call_offsets = Set.new
      end

      def analyze
        return super unless @ir_index
        cache = defined?(AuditAnalysisCache) && Thread.current[AuditAnalysisCache::SLOT]
        return cache.fetch(@raw, {'module_ir_symbols'=>@symbol_ids}) { analyze_ir } if cache
        analyze_ir
      end

      private
      def analyze_ir
        original = NativeRuntimeEdgeAudit::Analyzer.instance_method(:analyze)
        original = original.super_method until original.owner.equal?(NativeRuntimeEdgeAudit::Analyzer)
        report = original.bind_call(self)
        report['coverage']['analysis_backend'] = 'module_ir'
        report['coverage']['generated_callsite_location_unit'] = 'structural_node_ordinal'
        report['coverage']['aot_execution_callsite_digest_location_unit'] = 'structural_node_ordinal'
        %w[native_edges native_indirect_edges].each do |key|
          report.fetch(key).each { |row| row['location_unit'] = @ir_index.location_unit(row.fetch('offset')) }
        end
        report
      end

      def discover_calls
        return super unless @ir_index
        @ir_index.calls.each do |row|
          node, owner, callee = row.values_at(:node, :owner, :callee)
          if %w[call_indirect return_call_indirect call_ref return_call_ref].include?(callee)
            @indirect_rows << CallRef.new(start: node.start, finish: node.finish, owner: owner, callee: callee, expression: node)
            next
          end
          edge = NativeRuntimeEdgeAudit::RUNTIME_EDGE_CALLEES.include?(callee)
          witness = NativeRuntimeEdgeAudit::Analyzer::PARAMETER_WITNESS_CALLEES.include?(callee)
          next unless edge || witness
          @all_target_counts[callee] += 1 if edge
          aot = owner.match?(/\A\$vm_aot_\d+\z/)
          if edge && aot
            @aot_callsite_count += 1
            @aot_edge_counts[callee] += 1
            @aot_rows_digest.update([node.start, owner, callee].join("\0")); @aot_rows_digest.update("\n")
          end
          ref = CallRef.new(start: node.start, finish: node.finish, owner: owner, callee: callee, expression: node)
          @calls_by_callee[callee] << ref if witness
          @native_rows << ref if edge && !aot
        end
      end
      def expression_at(start) = @ir_index ? @ir_index.expression_at(start) : super
      def parse_expression(start, expected_finish = nil) = @ir_index ? @ir_index.expression_at(start) : super
      def owner_at(offset) = @ir_index ? @ir_index.owner_at(offset) : super
      def function_ast(name) = @ir_index ? @ir_index.function_ast(name) : super
      def call_arguments(ref)
        return super unless @ir_index && @ir_index.projected_call?(ref.start)
        @ir_index.full_call_node(ref.start).children.drop(2)
      end
      def finite_parameter_values(function_name, param_name, seen)
        return super unless @ir_index
        key = [function_name, param_name]
        return nil unless seen.add?(key)
        index = function_parameters(function_name).index(param_name)
        return nil unless index
        refs = @calls_by_callee[function_name]
        return nil if refs.empty?
        values = Set.new
        refs.each do |ref|
          incoming = @ir_index.argument_values(ref.start, index)
          unless incoming
            actual = call_arguments(ref)[index]
            return nil unless actual
            incoming = finite_source(actual, ref.owner, ref.start, seen.dup)
          end
          return nil unless incoming
          values |= incoming
        end
        values.empty? ? nil : values
      end
      def function_sha256(name)
        return super unless @ir_index
        @function_sha256_cache[name] ||= @ir_index.function_texts[name] && Digest::SHA256.hexdigest(@ir_index.function_texts.fetch(name))
      end
    end

    module ResultAdapter
      def initialize(**options)
        index = NativeRuntimeEdgeAuditIR.index_for(options.fetch(:emitted_wat))
        @ir_adapter_binding = NativeRuntimeEdgeAuditIR.adapter_binding if index
        super
      end
      def module_assembly_ir = NativeRuntimeEdgeAuditIR.index_for(emitted_wat)&.assembly
      def self_revalidate
        return false if @ir_adapter_binding && NativeRuntimeEdgeAuditIR.adapter_binding != @ir_adapter_binding
        super
      rescue NativeRuntimeEdgeAudit::AuditRejected, SystemCallError, ModuleIR::Invalid
        false
      end
    end

    module HostBindingAdapter
      def capture_host_transform_methods(source_root)
        return super unless Thread.current[NativeRuntimeEdgeAuditIR::SLOT]
        raise NativeRuntimeEdgeAudit::AuditRejected, 'structural HostCodec adapter is not loaded' unless defined?(HostCodecIR)
        NativeRuntimeEdgeAuditIR.adapter_binding
        [HostCodecIR, HostCodecIR.singleton_methods(false).sort.map { |name| [name, HostCodecIR.method(name)].freeze }.freeze]
      end
      def host_transform_methods_match?(contract, expected_methods, source_root)
        return super unless defined?(HostCodecIR) && contract.equal?(HostCodecIR)
        NativeRuntimeEdgeAuditIR.adapter_binding
        names = HostCodecIR.singleton_methods(false).sort
        expected_methods.is_a?(Array) && expected_methods.map(&:first) == names && expected_methods.all? { |name, method| HostCodecIR.method(name) == method }
      rescue NativeRuntimeEdgeAudit::AuditRejected, SystemCallError
        false
      end
    end
  end
  [IREPLoweringIR,IREPLoweringIR::Expression,IREPLoweringIR::Body].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter,path:File.join(__dir__,'irep_lowering_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_adapter(FlowLoweringIR,path:File.join(__dir__,'flow_lowering_ir.rb'))
  NativeRuntimeEdgeAuditIR.bind_adapter(FunctionEqualityIR, path: File.join(__dir__, 'function_equality_ir.rb'))
  NativeRuntimeEdgeAuditIR.bind_adapter(TypedAuditProjectionIR::Engine, path:File.join(__dir__, 'typed_audit_projection_ir.rb'))
  NativeRuntimeEdgeAuditIR.bind_adapter(TypedAuditProjectionIR::Census, path:File.join(__dir__, 'typed_audit_projection_ir.rb'))
  [TypedFunctionOutputIR,TypedFunctionOutputIR::Writer].each do |mod|
    NativeRuntimeEdgeAuditIR.bind_adapter(mod,path:File.join(__dir__,'typed_function_output_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_target(TypedFunctionOutputIR::Writer)
  [DefinitionOriginIR, DefinitionOriginIR::Builder].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter, path: File.join(__dir__, 'definition_origin_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_target(ModuleIR::AssemblyField)
  NativeRuntimeEdgeAuditIR.bind_target(DefinitionOriginIR, singleton: true)
  [FrameDefinitionOriginIR, FrameDefinitionOriginIR::Builder].each do |adapter|
    NativeRuntimeEdgeAuditIR.bind_adapter(adapter, path: File.join(__dir__, 'frame_definition_origin_ir.rb'))
  end
  NativeRuntimeEdgeAuditIR.bind_target(FrameDefinitionOriginIR, singleton: true)
  FrameDefinitionOriginIR::CLASSES.each do |target|
    NativeRuntimeEdgeAuditIR.bind_target(target) unless target.equal?(ModuleIR::IREPFlow::Node)
    NativeRuntimeEdgeAuditIR.bind_target(target, singleton: true)
  end
  [ModuleIR::NativeFoldedRecipeIR::Template, ModuleIR::NativeFoldedRecipeIR::Binding,
    ModuleIR::Function, ModuleIR::Instruction, ModuleIR::Ref, ModuleIR::Global].each do |target|
    NativeRuntimeEdgeAuditIR.bind_target(target)
  end
  NativeRuntimeEdgeAudit::Analyzer.prepend(NativeRuntimeEdgeAuditIR::AnalyzerAdapter)
  NativeRuntimeEdgeAudit::Result.prepend(NativeRuntimeEdgeAuditIR::ResultAdapter)
  NativeRuntimeEdgeAudit.singleton_class.prepend(NativeRuntimeEdgeAuditIR::HostBindingAdapter)
  [NativeRuntimeEdgeAuditIR, NativeRuntimeEdgeAuditIR::Index, NativeRuntimeEdgeAuditIR::CodeView,
    NativeRuntimeEdgeAuditIR::AnalyzerAdapter, NativeRuntimeEdgeAuditIR::ResultAdapter,
    NativeRuntimeEdgeAuditIR::HostBindingAdapter].each { |mod| NativeRuntimeEdgeAuditIR.bind_adapter(mod, path: __FILE__) }
end
