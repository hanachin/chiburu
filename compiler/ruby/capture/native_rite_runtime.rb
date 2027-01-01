# frozen_string_literal: true
# Loaded in a fresh Box alongside the generated functions.
class ::Chiburu
  def self.run(app)
    ::NativeRiteRuntime.register(app)
  end

  def self.export(name, &body)
    raise ArgumentError, 'export requires a block' unless body
    unless (Symbol === name || String === name) && /\A[a-zA-Z_]\w*\z/.match?(name.to_s) && name.to_s != 'then'
      raise ArgumentError, 'invalid export name'
    end
    ::NativeRiteRuntime.register(body, name.to_s.dup.freeze)
  end
end

module ::NativeRiteRuntime
  extend self
  BOX = Ruby::Box.current
  BOX_FEATURES = $LOADED_FEATURES
  # Ruby::Box shares the process argument array. A Rack application has
  # no command line, and must not see or consume the builder's arguments.
  Object.send(:remove_const, :ARGV)
  Object.const_set(:ARGV, [])
  ARGUMENTS = ::ARGV
  attr_reader :app

  def register(target, name = nil)
    raise ArgumentError, 'only one entry may be registered' if defined?(@app) && (@export || name)
    @export = name
    @app = target
  end

  @loaded = {}
  @autoloads = {}
  @staged_requires = {}
  @loader_events = []
  @file_inputs = {}
  @events = []
  @globals = {}
  @visibility = {}
  @visibility_edits = {}.compare_by_identity
  @protected_names = {}
  @module_function = {}
  @closures = {}.compare_by_identity
  @ruby2 = {}
  @definitions = {}
  @native_aliases = {}
  @generated = {}
  @eval_sources = {}.compare_by_identity
  @bindings = {}.compare_by_identity
  @eval_contexts = {}.compare_by_identity
  @eval_selectors = {}
  @eval_parents = {}.compare_by_identity
  @eval_methods = {}
  @declared = {}.compare_by_identity
  @unbound = {}.compare_by_identity
  @method_bodies = {}
  @constants = {}
  @extensions = []
  @extension_roots = {}
  @extension_methods = {}
  @adapters = {}
  @objects = {}.compare_by_identity
  @record_fields = {}
  @main = TOPLEVEL_BINDING.receiver

  # Save core operations before application classes have a chance to hide
  # reflection methods. Identity slots are shared with the event stream.
  FREEZE = Object.instance_method(:freeze)
  ALLOCATE = Class.instance_method(:allocate)
  SEND = BasicObject.instance_method(:__send__)
  INDIRECT_SEND = {send: Kernel.instance_method(:send), __send__: SEND}.freeze
  DEFINERS = %i[define_method define_singleton_method].each_with_object({}) do |key, methods|
    owner = key == :define_method ? Module : Kernel
    methods[key] = methods[key.to_s] = owner.instance_method(key)
  end.freeze
  PUBLIC_SEND = Kernel.instance_method(:public_send)
  PROTECTED = Module.instance_method(:protected_method_defined?)
  MEMBER = Module.instance_method(:===)
  MATCH_GROUP = MatchData.instance_method(:[])
  FROZEN = Object.instance_method(:frozen?)
  TYPE = Object.instance_method(:class)
  RANGE = Range
  RANGE_BEGIN = Range.instance_method(:begin)
  RANGE_END = Range.instance_method(:end)
  RANGE_EXCLUDE = Range.instance_method(:exclude_end?)
  RECORD = Struct
  RECORD_VALUES = Struct.instance_method(:values)
  DATA_RECORD = Data
  DATA_VALUES = Data.instance_method(:deconstruct)
  IVARS = Object.instance_method(:instance_variables)
  READ = Object.instance_method(:instance_variable_get)
  WRITE = Object.instance_method(:instance_variable_set)
  NAME = Module.instance_method(:name)
  ISEQ = RubyVM::InstructionSequence
  PROC_BINDING = Proc.instance_method(:binding)
  LAMBDA = Proc.instance_method(:lambda?)
  INSTANCE_METHOD = Module.instance_method(:instance_method)
  SINGLETON = Object.instance_method(:singleton_class)
  PROTECTED_METHODS = Module.instance_method(:protected_instance_methods)
  METHODS = Module.instance_method(:instance_methods)
  UNDEFINED_METHODS = Module.instance_method(:undefined_instance_methods)
  # The request runtime has its own core. Only undef entries added during
  # application initialization should overlay it (including via class_eval).
  @initial_undefs = {}.compare_by_identity
  [Class, Module, Encoding.singleton_class].each do |owner|
    entries = UNDEFINED_METHODS.bind_call(owner)
    @initial_undefs[owner] = entries unless entries.empty?
  end
  PRIVATE_METHODS = Module.instance_method(:private_instance_methods)
  CLASS_VARIABLES = Module.instance_method(:class_variables)
  CLASS_VARIABLE_GET = Module.instance_method(:class_variable_get)
  CONSTANTS = Module.instance_method(:constants)
  CONST_DEFINED = Module.instance_method(:const_defined?)
  CONST_GET = Module.instance_method(:const_get)
  AUTOLOAD = Module.instance_method(:autoload?)
  PARENT = Class.instance_method(:superclass)
  ANCESTORS = Module.instance_method(:ancestors)
  REPLACE_FIELDS = Array.instance_method(:replace)
  EACH = Array.instance_method(:each)
  PAIRS = Hash.instance_method(:each_pair)
  PROCESS_MODULE = ::Process
  PROCESS_PID = PROCESS_MODULE.method(:pid)
  CLOCK_GETTIME = PROCESS_MODULE.method(:clock_gettime)
  CLOCK_IDS = {CLOCK_MONOTONIC: ::Process::CLOCK_MONOTONIC, CLOCK_REALTIME: ::Process::CLOCK_REALTIME}.freeze
  MONITOR_CLASS = defined?(::Monitor) && ::Monitor
  MONITOR_METHODS = %i[initialize enter exit synchronize].to_h do |key|
    [key, MONITOR_CLASS&.instance_method(key)]
  end
  FIBER_CLASS = ::Fiber
  FIBER_CURRENT = FIBER_CLASS.method(:current)
  WEAK_MAP = ObjectSpace::WeakMap
  WEAK_PAIRS = WEAK_MAP.instance_method(:each_pair)
  WEAK_GET = WEAK_MAP.instance_method(:[])
  WEAK_METHODS = WEAK_MAP.instance_methods(false).sort

  # Start with a clean CRuby lexical scope. A binding made in dispatch
  # would expose the compiler's locals and install methods on this module.
  MODULE_BINDING = ISEQ.compile('-> { module_eval("binding") }').eval
  EXEC = BasicObject.instance_method(:instance_exec)
  METHOD = Kernel.instance_method(:method)

  def ruby_binding(receiver,scope)
    context = nil
    scope.reverse_each do |owner|
      next if owner.equal?(Object)
      factory = context ? context.eval('-> { module_eval("binding") }') : MODULE_BINDING
      context = EXEC.bind_call(owner,&factory)
    end
    context ||= ISEQ.compile('binding').eval
    return context if receiver.equal?(context.receiver)
    # instance_exec would change the target of a bare def to the singleton
    # class. Bind a temporary method without modifying the receiver's class.
    wrapper = Module.new
    wrapper.define_method(:capture,context.eval('proc { binding }'))
    wrapper.instance_method(:capture).bind_call(receiver)
  end

  def with_eval_locals(context)
    slots = @bindings.fetch(context).first
    sync_locals(context,slots,false)
    begin
      yield
    ensure
      sync_locals(context,slots,true)
    end
  end

  def captured_context(obj,key,block)
    return obj if Binding === obj && @bindings.key?(obj)
    if Proc === block && !@closures.key?(block)
      context = @eval_contexts[ISEQ.of(block)]
      return context if context
    end
    return @eval_contexts[ISEQ.of(obj)] if Proc === obj && %i[call [] yield ===].include?(key)
    return unless @eval_selectors[key]
    @eval_contexts[ISEQ.of(METHOD.bind_call(obj,key))]
  rescue NameError, TypeError
    nil
  end

  def sync_locals(context,slots,write_back)
    slots.each do |name,(registers,index)|
      if write_back
        registers[index] = context.local_variable_get(name)
      else
        context.local_variable_set(name,registers[index])
      end
    end
  end

  def builtin_eval?(obj,key,args)
    method = METHOD.bind_call(obj,key)
    return false if method.source_location
    case key
    when :binding then args.empty? && method.owner == Kernel
    when :eval
      method.owner == Binding || method.owner == Kernel || obj.equal?(Kernel)
    when :class_eval, :module_eval then method.owner == Module
    end
  rescue NameError, TypeError
    false
  end

  def evaluate(id,pc,obj,key,args,r,frame)
    receiver,scope,up,names = frame
    if key == :class_eval || key == :module_eval
      receiver = obj
      scope = [obj,*scope] unless obj.equal?(scope.first)
    end
    explicit = Binding === obj ? obj : (args[1] if key == :eval)
    unless explicit.nil?
      raise TypeError, "expected Binding" unless Binding === explicit
      context = explicit
      slots,scope = @bindings.fetch(context, [{},[context.receiver]])
    else
      context = ruby_binding(receiver,scope)
      slots = names.transform_values { |depth,index| [depth.zero? ? r : up.fetch(depth-1),index] }
    end
    owner = scope.first
    @bindings[context] = [slots,scope]
    if key == :binding
      sync_locals(context,slots,false)
      return context
    end
    source,*location = args
    @stage[:validate].call(key,source) if @stage
    location.shift if key == :eval && !(Binding === obj) && !location.empty?
    constants = CONSTANTS.bind_call(owner,false) if Module === owner
    previous = @evaluating
    @evaluating = {context: context, source: source, written: []}
    begin
      with_eval_locals(context) { context.eval(source,*location) }
    ensure
      @evaluating[:traces]&.each(&:disable)
      written = @evaluating[:written]
      has_blocks = @evaluating[:has_blocks]
      @evaluating = previous
      if has_blocks && Module === owner
        (METHODS.bind_call(owner,false) + PRIVATE_METHODS.bind_call(owner,false)).each do |name|
          @eval_selectors[name] = true if @eval_contexts[ISEQ.of(INSTANCE_METHOD.bind_call(owner,name))]
        end
      end
      if constants
        written |= CONSTANTS.bind_call(owner,false) - constants
        written.each do |name|
          next unless CONST_DEFINED.bind_call(owner,name,false)
          next if AUTOLOAD.bind_call(owner,name,false)
          value = CONST_GET.bind_call(owner,name,false)
          (@constants[token(owner)] ||= {})[name] = token(value)
          record(id,pc,:constant,owner,name,value)
        end
      end
    end
  end

  # Associate eval source with the actual compiled method, including indirect
  # eval calls. Filenames alone cannot distinguish two evals at the same site.
  def remember_eval(root, source)
    if @evaluating && @evaluating[:source] == source
      root.to_a.last.each do |ins|
        @evaluating[:written] << ins[1] if Array === ins && ins.first == :setconstant
      end
      context = @evaluating[:context]
    end
    lines = source.lines
    queue = [root]
    nested = false
    queue.each do |seq|
      @eval_sources[seq] = [lines, root.first_lineno]
      seq.each_child do |child|
        queue << child
        next unless context
        if seq.equal?(root)
          @eval_contexts[child] = context
          @evaluating[:has_blocks] = true if child.to_a[9] == :block
        elsif @eval_contexts[seq] && seq.to_a[9] == :block && child.to_a[9] == :method
          @eval_contexts[child] = context
        elsif @eval_contexts[seq] && seq.to_a[9] == :block && child.to_a[9] == :block
          @eval_parents[child] = seq
          @eval_contexts[child] = context
          nested = true
        end
      end
    end
    trace_eval_blocks(root) if nested
  end

  # Ruby exposes Proc#binding, but an installed method only exposes its ISEQ.
  # Remember the binding when define_method returns. The same block ISEQ may
  # install a different method on each iteration.
  def trace_eval_blocks(root)
    stack = []
    calls = TracePoint.new(:b_call, :b_return) do |event|
      if event.event == :b_call
        stack << event.binding
      else
        stack.pop
      end
    end
    definitions = TracePoint.new(:c_return) do |event|
      next if stack.empty?
      case event.method_id
      when :define_method then owner = event.self
      when :define_singleton_method then owner = SINGLETON.bind_call(event.self)
      else next
      end
      next unless Module === owner && Symbol === event.return_value
      method = INSTANCE_METHOD.bind_call(owner,event.return_value)
      @eval_methods[method] = stack.last if @eval_parents.key?(ISEQ.of(method))
    end
    @evaluating[:traces] = [calls,definitions]
    calls.enable(target: root)
    definitions.enable(target_thread: Thread.current)
  end

  # Proc#binding produces distinct Binding objects even for siblings. Compare
  # the underlying local slots after initialization. Equal values alone do
  # not imply that two closures share a variable.
  # Only probe names declared by the same lexical block. Restore the slot
  # before traversing the graph, including when reflection raises.
  def eval_cell(context,seq,name)
    original = context.local_variable_get(name)
    by_value = (@eval_slots[[seq,name]] ||= {}.compare_by_identity)
    bindings = (by_value[original] ||= [])
    return context if bindings.any? { |b| b.equal?(context) }
    unless bindings.empty?
      marker = Object.new
      begin
        context.local_variable_set(name,marker)
        shared = bindings.find { |b| marker.equal?(b.local_variable_get(name)) }
        return shared if shared
      ensure
        context.local_variable_set(name,original)
      end
    end
    bindings << context
    context
  end

  # Binding identities are only needed as cell keys. Keep the Binding
  # objects themselves out of the application object graph.
  def eval_source(context,name)
    id = @eval_frame_ids[context] ||= @eval_frame_ids.size
    ['eval',id,name]
  end

  # Flatten visible locals into the synthetic mrbc parent. A shadowed name
  # belongs to the innermost declaring block, not to the caller's register.
  def eval_block(callable,body,frames,cells,ref)
    seq = ISEQ.of(callable)
    root = @eval_contexts[seq]
    return unless root
    context = if !@eval_parents.key?(seq)
      root
    elsif Proc === callable
      PROC_BINDING.bind_call(callable)
    else
      @eval_methods[callable]
    end
    return unless context
    names,frame = frames[context] ||= begin
      slots = @bindings.fetch(root).first
      sync_locals(root,slots,false)
      locals = context.local_variables
      values = [context.receiver,*locals.map { |n| context.local_variable_get(n) }]
      sources = {}
      while (seq = @eval_parents[seq])
        seq.to_a.fetch(10).each do |name|
          next unless locals.include?(name) && !sources.key?(name)
          sources[name] = eval_source(eval_cell(context,seq,name),name)
        end
      end
      cells[values] = [nil,*locals.map do |name|
        next sources[name] if sources.key?(name)
        if (slot = slots[name])
          [ref.call(slot.first),slot.last]
        else
          eval_source(root,name)
        end
      end]
      [locals,ref.call(values)]
    end
    {body: body, locals: names, frame: frame}
  end

  def evaluated_body(method)
    seq = ISEQ.of(method)
    location = @eval_sources[seq]
    return unless location
    lines, base = location
    first, col, last, stop = seq.to_a.fetch(4).fetch(:code_location)
    body = lines.fetch(first-base).byteslice(col..)
    if first == last
      body = body.byteslice(0,stop-col)
    else
      body += lines[(first-base+1)...(last-base)].join
      body += lines.fetch(last-base).byteslice(0,stop)
    end
    if seq.to_a[9] == :block && lines.fetch(first-base).byteslice(0,col).match?(/->\s*\z/)
      return "->#{body}"
    end
    body.sub(/\Adef\s+self\./, 'def ')
  end

  # These bodies live only in the application's Box. The same definitions
  # are linked as Ruby methods for requests by the eval source recorder.
  # Never give a guest callback to the compiler process's finalizer queue.
  LIFETIME_OWNERS = [::GC.singleton_class, ::ObjectSpace.singleton_class]
  ::GC.singleton_class.class_eval(<<~'RUBY')
    def start(full_mark: true, immediate_mark: true, immediate_sweep: true)
      nil
    end
  RUBY
  ::ObjectSpace.singleton_class.class_eval(<<~'RUBY')
    def define_finalizer(object, callable = (omitted = true), &block)
      if ::Symbol === object || ::Integer === object || ::Float === object ||
          ::NilClass === object || ::TrueClass === object || ::FalseClass === object
        raise ::ArgumentError, "cannot define finalizer for #{object.class}"
      end
      raise ::FrozenError, "can't modify frozen #{object.class}" if object.frozen?
      if omitted
        raise ::ArgumentError, "tried to create Proc object without a block" unless block
        callable = block
      end
      unless callable.respond_to?(:call)
        raise ::ArgumentError, "wrong type argument #{callable.class} (should be callable)"
      end
      [0, callable].freeze
    end

    def undefine_finalizer(object)
      raise ::FrozenError, "can't modify frozen #{object.class}" if object.frozen?
      object
    end
  RUBY

  def class_body(type, child, scope)
    @source_owners[child] = [type, nil]
    visibility = @visibility.delete(type)
    exporting = @module_function.delete(type)
    send(:"f#{child}",type,[type,*scope])
  ensure
    @visibility[type] = visibility || :public
    @module_function[type] = exporting
  end

  def weak_entries(map,ref)
    # Live pairs are edges of the RubyState image, even when a key is
    # reachable only through another map. Never call an overridden reader.
    reader = begin
      METHOD.bind_call(map,:[])
    rescue NameError
      return
    end
    return unless reader.unbind == WEAK_GET
    pairs = []
    WEAK_PAIRS.bind_call(map) do |key,value|
      pairs << [ref.call(key),ref.call(value)]
    end
    pairs.sort_by!(&:first)
  end

  def graph
    @eval_slots = {}
    @eval_frame_ids = {}.compare_by_identity
    eval_frames = {}.compare_by_identity
    eval_cells = {}.compare_by_identity
    root = token(@app)
    nodes = {}
    queue = @objects.keys
    ref = lambda do |value|
      queue << value unless @objects.key?(value)
      token(value)
    end
    globals = @globals.transform_values { |value| ref.call(value) }
    # The request runtime can only reproduce the root fiber's identity.
    # Recheck the binding and implementation after guest initialization.
    fiber = if CONST_DEFINED.bind_call(Object, :Fiber, false) && !AUTOLOAD.bind_call(Object, :Fiber, false) &&
               FIBER_CLASS.equal?(CONST_GET.bind_call(Object, :Fiber, false)) &&
               (METHOD.bind_call(FIBER_CLASS, :current) rescue nil) == FIBER_CURRENT
      ref.call(FIBER_CLASS)
      FIBER_CURRENT.call
    end
    # Preserve the platform's clock IDs only with their original API. A
    # replacement method or module must go through guest dispatch.
    clock = CONST_DEFINED.bind_call(Object, :Process, false) && !AUTOLOAD.bind_call(Object, :Process, false) &&
            PROCESS_MODULE.equal?(CONST_GET.bind_call(Object, :Process, false)) &&
            (METHOD.bind_call(PROCESS_MODULE, :clock_gettime) rescue nil) == CLOCK_GETTIME &&
            CLOCK_IDS.all? { |key, id| CONST_DEFINED.bind_call(PROCESS_MODULE, key, false) &&
              !AUTOLOAD.bind_call(PROCESS_MODULE, key, false) && id.equal?(CONST_GET.bind_call(PROCESS_MODULE, key, false)) }
    if clock
      names = (@constants[ref.call(PROCESS_MODULE)] ||= {})
      CLOCK_IDS.each { |key, id| names[key] = ref.call(id) }
    end
    queue.each do |obj|
      id = token(obj)
      type = TYPE.bind_call(obj)
      node = {frozen: FROZEN.bind_call(obj), class_id: ref.call(type), ivars: {}}
      nodes[id] = node
      node[:guest_fiber_current] = true if fiber && fiber.equal?(obj)
      IVARS.bind_call(obj).each do |key|
        node[:ivars][key] = ref.call(READ.bind_call(obj,key))
      end
      case obj
      when Module
        if clock && PROCESS_MODULE.equal?(obj)
          node[:native_methods] = [:clock_gettime]
          node[:native_methods] << :pid if (METHOD.bind_call(obj, :pid) rescue nil) == PROCESS_PID
        end
        node[:native_methods] = [:current] if fiber && FIBER_CLASS.equal?(obj)
        if MONITOR_CLASS && MONITOR_CLASS.equal?(obj) && MONITOR_METHODS.all? { |key, original|
             (INSTANCE_METHOD.bind_call(obj, key) rescue nil) == original
           }
          node[:native_methods] = MONITOR_METHODS.keys
          node[:monitor_core] = 'reentrant-lock-v1'
        end
        node[:native_methods] = WEAK_METHODS if WEAK_MAP.equal?(obj)
        node[:name] = NAME.bind_call(obj)
        if @declared[obj] || node[:name] && @extension_roots.key?(node[:name].split('::',2).first)
          ref.call(SINGLETON.bind_call(obj))
        end
        node[:module] = !(Class === obj)
        ancestors = ANCESTORS.bind_call(obj)
        parent = PARENT.bind_call(obj) if Class === obj
        # CRuby stores Struct and Data slots and their native accessors outside the
        # instance variable table. Keep only bindings still owned by the class.
        if parent.equal?(RECORD) || parent.equal?(DATA_RECORD)
          owner = SINGLETON.bind_call(obj)
          selectors = METHODS.bind_call(owner,false)
          keys = parent.equal?(RECORD) ? [:members, :keyword_init?] : [:members]
          native = keys.all? do |key|
            next false unless selectors.include?(key)
            method = METHOD.bind_call(obj, key)
            method.owner == owner && !method.source_location && method.original_name == key
          end
          if native
            node[:struct_members] = METHOD.bind_call(obj, :members).call
            node[:struct_keyword_init] = METHOD.bind_call(obj, :keyword_init?).call if parent.equal?(RECORD)
            node[:struct_accessors] = {}
          end
        end
        # A parent's prepends appear before that parent in ancestors.
        ancestors = ancestors.take(ancestors.size - ANCESTORS.bind_call(parent).size) if parent
        pos = ancestors.index(obj)
        node[:prepends] = ancestors.take(pos).map(&ref) if pos && pos > 0
        node[:includes] = ancestors.drop(pos+1).map(&ref) if pos
        if Class === obj && obj.singleton_class?
          node[:attached] = ref.call(obj.attached_object)
        end
        # Undef/remove and reassignment can happen indirectly via eval or
        # callbacks. Keep history in events, only live bindings in the graph.
        private_names = PRIVATE_METHODS.bind_call(obj,false)
        protected_names = PROTECTED_METHODS.bind_call(obj,false)
        # Use the live public/protected names, including inherited visibility
        # changes, prepends and undef. An implementation can still be opaque.
        node[:instance_names] = METHODS.bind_call(obj).sort
        names = METHODS.bind_call(obj,false) + private_names
        node[:visibility] = private_names.to_h { |k| [k,:private] }
        protected_names.each { |k| node[:visibility][k] = :protected }
        undefined = UNDEFINED_METHODS.bind_call(obj) - @initial_undefs.fetch(obj, [])
        node[:undefined_methods] = undefined unless undefined.empty?
        node[:definitions] = @definitions.fetch(id, {}).slice(*names)
        node[:generated] = @generated.fetch(id, {}).slice(*names)
        # Preserve C-only selectors so that a reached unsupported call
        # cannot silently become a Ruby NoMethodError in the request.
        base = if node[:attached]
          NAME.bind_call(obj.attached_object) if Module === obj.attached_object
        else
          node[:name]
        end
        if base && (feature = @extension_roots[base.split('::',2).first])
          owner = node[:attached] ? "SingletonClass:#{base}" : base
          native = names.select { |key| Module.instance_method(:instance_method).bind_call(obj,key).source_location.nil? }
          @extension_methods[owner] = native.to_h { |key| [key,feature] } unless native.empty?
        end
        node[:aliases] = {}
        declared = @declared[obj] || (node[:attached] && @declared[obj.attached_object])
        names.each do |key|
          method = INSTANCE_METHOD.bind_call(obj,key)
          method = method.super_method while method && method.owner != obj
          tracked = node[:definitions].key?(key) || node[:generated].key?(key)
          body = evaluated_body(method) if method
          if !method || (!tracked && !body && @visibility_edits.dig(obj,key) && method.original_name == key)
            # A subclass can change an inherited method's visibility without
            # defining a new body. Preserve the lookup override separately.
            if declared
              (node[:visibility_overrides] ||= {})[key] = node[:visibility].fetch(key,:public)
            end
            next
          end
          original = method.original_name
          if node[:struct_members] && !tracked && !method.source_location
            slot = node[:struct_members].index(original)
            writer = !slot && original.to_s.end_with?('=')
            slot ||= node[:struct_members].index(original.to_s.delete_suffix('=').to_sym) if writer
            node[:struct_accessors][key] = [slot, writer] if slot
          end
          if (binding = @native_aliases.dig(id,key)) && binding.first == method && !node.dig(:struct_accessors,key)
            # A later Ruby definition of the source selector does not
            # change the implementation retained by alias_method.
            node[:definitions].delete(key)
            node[:generated].delete(key)
            (node[:native_aliases] ||= {})[key] = {owner: ref.call(binding.last), name: original}
            next
          end
          node[:aliases][key] = original if original != key
          if body
            context = @eval_contexts[ISEQ.of(method)]
            if context
              scope = @bindings.fetch(context).last
              (node[:eval_scopes] ||= {})[key] = scope.map(&ref)
            end
            if body.start_with?('def ')
              node[:definitions].delete(key)
              node[:generated][key] = body
            elsif context && (block = eval_block(method,body,eval_frames,eval_cells,ref))
              node[:definitions].delete(key)
              node[:generated].delete(key)
              (node[:eval_blocks] ||= {})[key] = block
            else
              (node[:unlinked] ||= []) << key
            end
          elsif declared && !tracked && original == key && method.source_location
            (node[:unlinked] ||= []) << key
          end
        end
        node[:class_variables] = CLASS_VARIABLES.bind_call(obj,false).to_h do |key|
          [key,ref.call(CLASS_VARIABLE_GET.bind_call(obj,key))]
        end
        node[:constants] = {}
        @constants.fetch(id, {}).each_key do |key|
          next unless CONST_DEFINED.bind_call(obj,key,false)
          next if AUTOLOAD.bind_call(obj,key,false)
          node[:constants][key] = ref.call(CONST_GET.bind_call(obj,key,false))
        end
        node[:private_constants] = node[:constants].keys - CONSTANTS.bind_call(obj,false)
        node[:superclass] = ref.call(parent) if parent
      when RANGE
        node[:begin] = ref.call(RANGE_BEGIN.bind_call(obj))
        node[:end] = ref.call(RANGE_END.bind_call(obj))
        node[:exclude_end] = RANGE_EXCLUDE.bind_call(obj)
      when RECORD, DATA_RECORD
        # values/deconstruct allocate a new array on each walk. The backing
        # slots belong to the same record, even when a field has changed.
        fields = @record_fields[id] ||= []
        reader = RECORD === obj ? RECORD_VALUES : DATA_VALUES
        REPLACE_FIELDS.bind_call(fields, reader.bind_call(obj))
        node[:struct_values] = ref.call(fields)
      when Array
        node[:cell_sources] = eval_cells[obj] if eval_cells.key?(obj)
        node[:elements] = []
        EACH.bind_call(obj) { |v| node[:elements] << ref.call(v) }
      when Hash
        node[:default] = ref.call(obj.default) unless obj.default_proc
        node[:default_proc] = ref.call(obj.default_proc) if obj.default_proc
        node[:entries] = []
        PAIRS.bind_call(obj) { |k,v| node[:entries] << [ref.call(k),ref.call(v)] }
      when WEAK_MAP
        node[:weak_entries] = weak_entries(obj,ref) if type.equal?(WEAK_MAP)
      when UnboundMethod
        # A generated method can outlive remove_method or a redefinition.
        # Save the body of this exact object, independently of the final table.
        if (body = evaluated_body(obj)) && body.start_with?('def ')
          context = @eval_contexts[ISEQ.of(obj)]
          scope = context ? @bindings.fetch(context).last : [obj.owner]
          node[:owner] = ref.call(obj.owner)
          node[:selector] = obj.name
          node[:generated] = {obj.original_name => body}
          node[:eval_scopes] = {obj.original_name => scope.map(&ref)}
        elsif (definition = @unbound[obj])
          node[:method] = definition
          node[:owner] = ref.call(obj.owner)
          node[:selector] = obj.name
        end
      when Proc
        if (meta = @closures[obj])
          child, scope, up = meta
          node[:irep] = child
          node[:strict] = meta.fetch(4)
          if (mid = meta[5])
            node[:method_entry] = [ref.call(mid.first),mid.last]
          end
          node[:scope] = scope.map(&ref)
          node[:frames] = up.map(&ref)
        elsif @eval_contexts.key?(ISEQ.of(obj)) && (body = evaluated_body(obj)) &&
              (block = eval_block(obj,body,eval_frames,eval_cells,ref))
          node[:eval_proc] = block
          node[:strict] = LAMBDA.bind_call(obj)
          node[:scope] = @bindings.fetch(@eval_contexts.fetch(ISEQ.of(obj))).last.map(&ref)
        end
      when String
        string = String.new(obj)
        node[:bytes] = string.unpack1('H*')
        node[:string_mode] = string.encoding == Encoding::BINARY ? 'binary' : 'utf8'
      when Regexp
        node[:pattern] = obj.source
        node[:options] = obj.options
      when Symbol, Integer, Float, true, false, nil
        node[:value] = obj
      end
    end
    adapters = @adapters.filter_map do |name,(target,method,*dependencies)|
      next unless dependencies.all? { |body| target.instance_method(body.name) == body }
      next unless target.respond_to?(method.name) && target.method(method.name) == method
      next unless Object.const_get(name).equal?(target)
      [name,method.name]
    rescue NameError
      nil
    end
    pending = @autoloads.filter_map do |(owner,key),(path,name)|
      next if CONST_DEFINED.bind_call(owner,key,false)
      dest = FEATURES.fetch(path)[name]
      {owner: NAME.bind_call(owner), name: key, feature: name,
       path: ROOTS.key?(dest) ? dest : nil, resolution: ROOTS.key?(dest) ? 'ruby' : 'unresolved'}
    end
    {root: root, export: @export, nodes: nodes, globals: globals, autoloads: pending, loader_events: @loader_events, file_inputs: @file_inputs.keys.sort, extensions: @extensions, adapters: adapters,
     extension_methods: @extension_methods}
  end

  def wrap_for_release
    return if @export
    @app = Host::Rack::Application.new(Host::Rack::Boundary.new(@app))
  end

  def result
    raise 'no registered application' unless @app
    LIFETIME_OWNERS.each { |owner| token(owner) }
    [FrozenError, IOError, EOFError, SystemCallError, Errno, Errno::EMFILE].each { |klass| token(klass) }
    snapshot = graph
    [@app, @loaded.keys, @events.dup, @objects.dup, snapshot]
  end

  def token(obj)
    @objects[obj] ||= @objects.size
  end

  def record(id,pc,action,obj,key,value)
    @events << [id,pc,action,token(obj),key,token(value)]
    value
  end

  def read_iv(id,pc,obj,key)
    value = READ.bind_call(obj,key)
    stage_read(obj,key,value) if @stage
    record(id,pc,:read,obj,key,value)
  end

  def write_iv(id,pc,obj,key,value)
    if @stage
      throw :stage_refusal, 'field write after generated call' if @stage[:body]
      if obj.equal?(@stage[:receiver])
        raise 'unsupported staged field' unless String === value || value.nil? || value == true || value == false
        @stage[:writes][key] = value
      elsif stage_saved(obj) || @stage[:locals].key?(obj)
        raise 'generator modifies initialized state'
      end
    end
    record(id,pc,:write,obj,key,WRITE.bind_call(obj,key,value))
  end

  def set_const(id,pc,obj,key,value)
    raise 'generator modifies constants' if @stage
    obj.const_set(key,value)
    (@constants[token(obj)] ||= {})[key] = token(value)
    record(id,pc,:constant,obj,key,value)
  end

  def load_unit(path)
    return false if @loaded.key?(path)
    id = ROOTS.fetch(path)
    @loaded[path] = id
    begin
      send(:"f#{id}", @main, [Object])
      if path.end_with?('/openssl/digest.rb') && @extensions.any? { |ext| ext[:feature]=='openssl.so' }
        digest = ::OpenSSL::Digest::SHA256
        @adapters['OpenSSL::Digest::SHA256'] = [digest,digest.method(:hexdigest),
          digest.instance_method(:initialize),digest.instance_method(:hexdigest)]
      end
    rescue Exception
      @loaded.delete(path)
      raise
    end
    true
  end

  def feature(path,name,relative=false)
    destination = FEATURES.fetch(path)[name]
    raise LoadError, "optional extension unavailable: #{name}" if destination == 'ruby_fallback'
    return destination if destination&.end_with?('.so', '.bundle')
    return destination if ROOTS.key?(destination)
    base = relative ? File.expand_path(name, File.dirname(path)) : name
    match = ROOTS.keys.find { |f| f == base || f == "#{base}.rb" || f.end_with?("/lib/#{base}.rb") }
    return match if match
    return "#{name}.so" if destination == "builtin://#{name}" && %w[socket date_core].include?(name)
    return false if destination == "builtin://#{name}" && %w[fiber thread set].include?(name)
    raise LoadError, "unlinked #{name} (#{destination}) from #{path}"
  end

  # Match the captured registration itself. Never turn analyzer input into
  # an arbitrary const_get, path lookup, or Ruby expression in the Box.
  def fire_pending(namespace, name, feature_name, target, via_require)
    entry = @autoloads.find do |(owner, key), (_, registered)|
      NAME.bind_call(owner) == namespace && key.to_s == name && registered == feature_name
    end
    raise LoadError, "stale autoload #{namespace}::#{name}" unless entry && ROOTS.key?(target)
    (owner, key), (source, _) = entry
    FEATURES.fetch(source)[feature_name] = target
    return constant(owner, key, false) unless via_require

    # Explicit require can register several names, or raise LoadError and
    # leave partial definitions. Do not perform an extra constant lookup.
    event = {kind: :require, irep: via_require.fetch('irep'), pc: via_require.fetch('pc'),
             feature: feature_name, path: target}
    @loader_events << event
    first_call = @events.size
    first_load = @loader_events.size
    already_loaded = @loaded.keys
    begin
      load_unit(target)
      @staged_requires[feature_name] = false
    rescue LoadError => error
      event[:failed] = true
      @staged_requires[feature_name] = error
      # The last lookup failed before load_unit. Every preceding require
      # must have been a no-op. The transpiler checks the intervening code.
      calls = @events.drop(first_call)
      loads = @loader_events.drop(first_load)
      return unless calls.size == loads.size + 1
      return unless calls.all? { |rid,_,op,_,key| rid == ROOTS[target] && op == :send && %i[require require_relative].include?(key) }
      return unless loads.all? { |item| item[:path] == false || already_loaded.include?(item[:path]) }
      calls.last[1]
    end
  end

  def constant(owner,key,inherit=true)
    if @stage && (request = @autoloads[[owner,key]]) && !CONST_DEFINED.bind_call(owner,key,false)
      throw :stage_refusal, {load_request: {owner: NAME.bind_call(owner), name: key, feature: request.last}}
    end
    if (request=@autoloads.delete([owner,key]))
      unless CONST_DEFINED.bind_call(owner,key,false)
        @loader_events << {kind: 'autoload_fire', owner: NAME.bind_call(owner), constant: key, feature: request.last}
        begin
          load_unit(feature(*request))
        rescue Exception
          @autoloads[[owner,key]] = request
          raise
        end
      end
    end
    CONST_GET.bind_call(owner,key,inherit)
  end

  def preload(path)
    path.delete_prefix('::').split('::').reduce(Object) do |owner,name|
      raise ArgumentError, "invalid namespace in preloaded constant: #{path}" unless Module === owner
      key = name.to_sym
      unless CONST_DEFINED.bind_call(owner,key,false) || @autoloads.key?([owner,key])
        raise ArgumentError, "preloaded constant is missing: #{path}"
      end
      constant(owner,key,false)
    end
  end

  def resolve(scope,key)
    return ENVIRONMENT if key == :ENV
    parts = key.to_s.delete_prefix('::').split('::').map(&:to_sym)
    first = parts.shift
    owner = scope.find { |m| m != Object && (m.const_defined?(first,false) || @autoloads.key?([m,first])) }
    owner ||= scope.first.ancestors.find { |m| m.const_defined?(first,false) || @autoloads.key?([m,first]) }
    parts.reduce(constant(owner || Object,first)) { |m,k| constant(m,k) }
  end

  def defined_constant(scope,key)
    resolve(scope,key)
    'constant'
  rescue NameError
    nil
  end

  def open_type(id,pc,parent,key,superclass)
    if parent.const_defined?(key,false)
      type = parent.const_get(key,false)
      # An empty reopening can be the only reference to a nested class
      # installed by a native extension (e.g. an exception in a rescue).
      if (name = NAME.bind_call(parent)) && @extension_roots.key?(name.split('::',2).first)
        (@constants[token(parent)] ||= {})[key] = token(type)
      end
      return type
    end
    type = superclass ? Class.new(superclass) : Module.new
    @declared[type] = true
    set_const(id,pc,parent,key,type)
  end

  def register_method(id,pc,type,key,child,scope,body=nil)
    # Retain the actual body, including older definitions still referenced
    # by a Method and closures installed with define_method.
    method = INSTANCE_METHOD.bind_call(type,key)
    method = method.super_method while method && !method.owner.equal?(type)
    @method_bodies[method] = child if method
    @generated[token(type)]&.delete(key)
    methods = (@definitions[token(type)] ||= {})
    methods[key] = {irep: child, scope: scope.map { |m| token(m) }, closure: body && token(body)}
    @events << [id,pc,:define,token(type),key,child]
  end

  def install_alias(owner,name,original)
    result = SEND.bind_call(owner,:alias_method,name,original)
    remember_alias(owner,name,original)
    result
  end

  # An alias retains the selected body even if the original is replaced
  # or removed before the Box publishes its graph.
  def remember_alias(owner,name,original)
    return unless Module === owner && (Symbol === name || String === name) &&
      (Symbol === original || String === original)
    name, original = name.to_sym, original.to_sym
    source = INSTANCE_METHOD.bind_call(owner,original)
    source_id = token(source.owner)
    definition = @definitions.dig(source_id,original)
    unless definition
      if !source.source_location && !@generated.dig(source_id,original)
        prior = @native_aliases.dig(source_id,original)
        origin = prior && prior.first == source ? prior.last : source.owner
        @definitions[token(owner)]&.delete(name)
        @generated[token(owner)]&.delete(name)
        (@native_aliases[token(owner)] ||= {})[name] = [INSTANCE_METHOD.bind_call(owner,name), origin]
      end
      return
    end
    @generated[token(owner)]&.delete(name)
    (@definitions[token(owner)] ||= {})[name] = definition.merge(
      alias_owner: definition.fetch(:alias_owner, token(source.owner)))
  end

  def apply_visibility(type,key)
    # CRuby assigns private visibility to constructors and copy hooks.
    return if %i[initialize initialize_copy initialize_clone initialize_dup respond_to_missing?].include?(key)
    visibility = @visibility.fetch(type,:public)
    @protected_names[key] = true if visibility == :protected
    SEND.bind_call(type,visibility,key)
  end

  def install(id,pc,type,key,child,scope)
    @source_owners[child] = [type, key]
    rt = self
    SEND.bind_call(type,:define_method,key) do |*args,**kw,&block|
      rt.send(:"f#{child}",self,scope,[],args,kw,block,[type,key])
    end
    apply_visibility(type,key)
    type.send(:module_function,key) if @module_function[type]
    register_method(id,pc,type,key,child,scope)
    register_method(id,pc,type.singleton_class,key,child,scope) if @module_function[type]
    key
  end

  def closure(child,obj,scope,up,mid,home,matches)
    rt = self
    escape = Object.new
    body = BasicObject.instance_method(:instance_exec).bind_call(obj) do
      if SPECS.fetch(child).zero?
        next ::Kernel.proc { rt.send(:"f#{child}",self,Module === self && !equal?(obj) ? [self,*scope] : scope,up,[],{},nil,mid,home,escape,matches) }
      end
      ::Kernel.proc do |*args,**kw,&block|
        rt.send(:"f#{child}",self,Module === self && !equal?(obj) ? [self,*scope] : scope,up,args,kw,block,mid,home,escape,matches)
      end
    end
    @closures[body] = [child,scope,up,escape,home.nil?,mid]
    body
  end

  def split_array(obj,pre,post)
    rest = (Array === obj ? obj : [obj]).drop(pre)
    suffix = rest.pop(post)
    [rest,*suffix,*Array.new(post-suffix.size)]
  end

  # ARGARY (implicit super) reads the method's argument vector too.
  # Keep a converted positional options hash in that vector.
  def append_options(args,kw,mid)
    args + [@ruby2[mid] ? Hash.ruby2_keywords_hash(kw) : kw]
  end

  def bind_args(r,args,kw,blk,strict,spec)
    req = spec >> 18 & 31
    opt = spec >> 13 & 31
    rest = spec >> 12 & 1
    post = spec >> 7 & 31
    keys = spec & 126 != 0
    args = args.first if !strict && args.size == 1 && Array === args.first && req+opt+post+rest > 1
    n = args.size - req - post
    if strict && (n < 0 || (rest.zero? && n > opt))
      raise ArgumentError, "got #{args.size}, expected #{req}+#{opt}"
    end
    supplied = n.clamp(0,opt)
    (req+supplied).times { |j| r[j+1]=args[j] }
    r[req+opt+1] = args.drop(req+opt).take([n-opt,0].max) if rest>0
    slot = 1+req+opt+rest
    post.times { |j| r[slot+j] = args[[req,args.size-post].max+j] }
    slot += post
    r[slot] = kw if keys
    r[slot+(keys ? 1 : 0)] = blk
    supplied
  end

  def builtin_selector?(obj, original)
    method = METHOD.bind_call(obj, original.name)
    method.owner.equal?(original.owner) && method.original_name == original.name && !method.source_location
  rescue NameError
    false
  end

  def invoke(id,pc,path,obj,key,r,a,spec,has_block,mid,blk,frame=nil,matches=nil)
    pos = spec & 15
    keys = spec >> 4 & 15
    slot = a+1
    args = pos.zero? ? [] : (pos == 15 ? r[slot] : r[slot,pos])
    slot += pos == 15 ? 1 : pos
    kw = keys == 15 ? r[slot] : Hash[*r[slot,2*keys]]
    slot += keys == 15 ? 1 : keys*2
    if pos == 15 && keys.zero? && Hash === args.last && Hash.ruby2_keywords_hash?(args.last)
      kw = args.last
      args = args[0...-1]
    end
    block = has_block ? r[slot] : nil
    # A reflective call to the built-in definer installs the same captured
    # closure as a direct call. Respect overrides of both selectors.
    if !@stage && (sender = INDIRECT_SEND[key]) && kw.empty? &&
       (Symbol === args.first || String === args.first) && (definer = DEFINERS[args.first]) &&
       definer.owner === obj && builtin_selector?(obj, sender) && builtin_selector?(obj, definer)
      key = definer.name
      args = args.drop(1)
    end
    if @stage
      stage_guard(obj,key,args,kw,block)
      if key == :bind_call && UnboundMethod === obj && kw.empty?
        return stage_bind(obj,args,block)
      end
    end
    event = [id,pc,:send,token(obj),key,args.map { |v| token(v) },kw.map { |k,v| [token(k),token(v)] },token(block)]
    @events << event
    # __send__ bypasses visibility. Check the actual caller in register 0
    # before dispatch, including calls from a block with lexical self.
    result = if @protected_names[key] && protected_denied?(obj,key,r[0])
      PUBLIC_SEND.bind_call(obj,key,*args,**kw,&block)
    elsif frame && !block && kw.empty? && builtin_eval?(obj,key,args)
      evaluate(id,pc,obj,key,args,r,frame)
    elsif !@bindings.empty? && (context = captured_context(obj,key,block))
      with_eval_locals(context) { dispatch(path,obj,key,args,kw,block,mid,blk,id,pc,matches) }
    elsif block && (meta = @closures[block])
      catch(meta.fetch(3)) { dispatch(path,obj,key,args,kw,block,mid,blk,id,pc,matches) }
    else
      dispatch(path,obj,key,args,kw,block,mid,blk,id,pc,matches)
    end
    if @stage && @stage[:locals].empty? && obj.equal?(@stage[:receiver]) && args.empty? && kw.empty?
      field = :"@#{key}"
      stage_read(obj,field,result) if IVARS.bind_call(obj).include?(field) && READ.bind_call(obj,field).equal?(result)
    end
    case key
    when :new
      @declared[result] = true if (obj.equal?(Class) || obj.equal?(Module)) && Module === result
    when :const_set
      if Module === obj && (Symbol === args.first || String === args.first)
        name = args.first.to_sym
        (@constants[token(obj)] ||= {})[name] = token(result)
        record(id,pc,:constant,obj,name,result)
      end
    when :instance_variable_set
      if Symbol === args.first || String === args.first
        record(id,pc,:write,obj,args.first.to_sym,result)
      end
    when :extend
      token(obj.singleton_class) if Module === obj
    when :private, :protected, :public
      if Module === obj && !args.empty?
        edits = (@visibility_edits[obj] ||= {})
        args.flatten.each do |name|
          edits[name.to_sym] = true
          @protected_names[name.to_sym] = true if key == :protected
        end
      end
    when :alias_method
      remember_alias(obj,*args) if args.length == 2 && Symbol === result
    when :module_function
      args.each do |key_name|
        owner = obj.instance_method(key_name).owner
        copy_generated(owner,key_name.to_sym,obj.singleton_class,key_name.to_sym)
        definition = @definitions.dig(token(owner),key_name.to_sym)
        (@definitions[token(obj.singleton_class)] ||= {})[key_name.to_sym] = definition if definition
      end
    when :instance_method
      definition = @definitions.dig(token(obj),args.first.to_sym)
      @unbound[result] = definition if definition
    when :attr, :attr_reader, :attr_writer, :attr_accessor
      # Module#attr supports a trailing boolean. Use the selectors CRuby
      # actually installed, including writer names.
      if Module === obj && Array === result
        table = (@generated[token(obj)] ||= {})
        result.each do |selector|
          next unless Symbol === selector
          name = selector.to_s.delete_suffix('=')
          next unless /\A[a-zA-Z_]\w*\z/.match?(name)
          apply_visibility(obj,selector) if @visibility[obj] && @visibility[obj] != :public
          @definitions[token(obj)]&.delete(selector)
          table[selector] = if selector.to_s.end_with?('=')
            "def #{name}=(value); @#{name}=value; end"
          else
            "def #{name}; @#{name}; end"
          end
        end
      end
    end
    event << token(result)
    result
  end

  def protected_denied?(obj,key,caller_self)
    type = Module === obj ? SINGLETON.bind_call(obj) : TYPE.bind_call(obj)
    return false unless PROTECTED.bind_call(type,key)
    owner = INSTANCE_METHOD.bind_call(type,key).owner
    !MEMBER.bind_call(owner,caller_self)
  end

  def extension_name(path)
    File.basename(path).sub(/\.bundle\z/, '.so')
  end

  # The extension may use a cached absolute path when Rake loaded it
  # before the Box was created. Register the linked implementation under
  # that path while the extension defines the classes its wrapper needs.
  def extension(path)
    feature = {'strscan.so'=>'strscan/strscan.rb', 'openssl.so'=>'digest.rb', 'psych.so'=>'psych/syntax_error.rb'}[extension_name(path)]
    wrapper = feature && ROOTS.keys.find { |file| file.end_with?("/#{feature}") }
    # Standard native components may require their own Ruby wrapper.
    # It has already run as RITE even after the initial shim is gone.
    component = NATIVE_WRAPPERS[path]
    wrapper ||= component if component && @loaded.key?(component)
    # An autoload can resume from the build process. Require in the
    # original Box so native constants are installed alongside its classes.
    return BOX.require(path) unless wrapper
    BOX_FEATURES << wrapper unless BOX_FEATURES.include?(wrapper)
    load_unit(wrapper) if feature && feature != 'strscan/strscan.rb'
    loaded = BOX.require(path)
    load_unit(wrapper) if feature == 'strscan/strscan.rb'
    loaded
  ensure
    BOX_FEATURES.delete(wrapper) if wrapper && !@loaded.key?(wrapper)
  end

  # Preserve generated bodies such as attribute readers across method copies.
  def copy_generated(owner,original,target,name)
    source = @generated.dig(token(owner),original)
    return unless source
    raise ArgumentError, "unsupported generated method name" unless /\A[a-zA-Z_]\w*[?!=]?\z/.match?(name.to_s)
    (@generated[token(target)] ||= {})[name] = source.sub(/\A\s*def\s+[^\s(;]+/, "def #{name}")
  end

  # Native regexp operations write the caller's $~. Capture it in this
  # frame, including each intermediate match yielded by scan or gsub.
  def match_send(obj,key,args,block,matches)
    if obj.equal?(Regexp) && key == :last_match
      $~ = matches[0]
      return Regexp.last_match(*args)
    end
    native = (Regexp === obj && %i[=== =~ match].include?(key)) ||
      (String === obj && (%i[scan match sub sub! gsub gsub!].include?(key) || Regexp === args.first))
    unless native && !METHOD.bind_call(obj,key).source_location
      return SEND.bind_call(obj,key,*args,&block)
    end
    $~ = matches[0]
    value = if block
      SEND.bind_call(obj,key,*args) do |*items|
        matches[0] = $~
        block.call(*items)
      end
    else
      SEND.bind_call(obj,key,*args)
    end
    matches[0] = $~
    value
  end

  def backref_read?(obj,key,args,kw,block)
    return false unless MatchData === obj && kw.empty? && !block
    case key
    when :__group then args.size == 1 && Integer === args.first
    when :__pre_match, :__post_match, :__last_group then args.empty?
    else false
    end
  end

  def dispatch(path,obj,key,args,kw,block,mid,blk,id,pc,matches)
    # Prism mrbc reads backreferences through internal MatchData sends.
    # Read CRuby's special variables in this frame, even if the guest has
    # overridden MatchData#[] or the public pre_match/post_match methods.
    if backref_read?(obj,key,args,kw,block)
      case key
      when :__group
        return MATCH_GROUP.bind_call(obj,args.first)
      when :__pre_match, :__post_match, :__last_group
        $~ = obj
        return $` if key == :__pre_match
        return $' if key == :__post_match
        return $+
      end
    end
    return match_send(obj,key,args,block,matches) if matches && kw.empty?
    case key
    when :caller, :caller_locations
      method = METHOD.bind_call(obj,key)
      if !method.source_location && (method.owner.equal?(Kernel) || method.owner.equal?(KERNEL_SINGLETON))
        return source_callers(key, *args, **kw)
      end
      SEND.bind_call(obj,key,*args,**kw,&block)
    when :source_location
      if args.empty? && kw.empty? && !METHOD.bind_call(obj,key).source_location
        source = original_definition(obj)
        return source if source
      end
      SEND.bind_call(obj,key,*args,**kw,&block)
    when :__dir__
      if args.empty? && kw.empty? && METHOD.bind_call(obj,key).owner.equal?(Kernel) &&
         !METHOD.bind_call(obj,key).source_location
        return File.dirname(File.expand_path(path))
      end
      SEND.bind_call(obj,key,*args,**kw,&block)
    when :read, :binread, :file?, :exist?
      if File.equal?(obj) && String === args.first && !METHOD.bind_call(obj,key).source_location
        @file_inputs[File.expand_path(args.first)] = true
      end
      SEND.bind_call(obj,key,*args,**kw,&block)
    when :parameters
      if args.empty? && kw.empty? && (UnboundMethod === obj || Method === obj) &&
         !METHOD.bind_call(obj,key).source_location
        body = Method === obj ? obj.unbind : obj
        if (id = @method_bodies[body]) && PARAMETERS.key?(id)
          return PARAMETERS.fetch(id).map(&:dup)
        end
      end
      SEND.bind_call(obj,key,*args,**kw,&block)
    when :require, :require_relative
      if @stage && key == :require
        if @staged_requires.key?(args.first)
          failure = @staged_requires.fetch(args.first)
          raise failure if failure
          return false
        end
        row = @autoloads.find { |(owner,name),(_,file)| file == args.first && !CONST_DEFINED.bind_call(owner,name,false) }
        if row
          owner, name = row.first
          raise LoadError, "feature unavailable: #{args.first}" if @stage[:unavailable].include?(args.first)
          throw :stage_refusal, {load_request: {owner: NAME.bind_call(owner), name: name, feature: args.first,
                                                require: {irep: id, pc: pc}}}
        end
      end
      dest = feature(path,args.first,key==:require_relative)
      raise LoadError, "not loaded during initialization: #{args.first}" if @stage && dest && !@loaded[dest]
      @loader_events << {kind: key, irep: id, pc: pc, feature: args.first, path: dest}
      return false unless dest
      return load_unit(dest) unless dest.end_with?('.so', '.bundle')
      before = CONSTANTS.bind_call(Object,false)
      loaded = extension(dest)
      (CONSTANTS.bind_call(Object,false) - before).each do |name|
        next if AUTOLOAD.bind_call(Object,name,false)
        target = CONST_GET.bind_call(Object,name,false)
        next unless Module === target
        @extension_roots[name.to_s] ||= extension_name(dest)
        token(target)
      end
      if extension_name(dest) == 'openssl.so'
        # Request-only namespaces may never be read in the initializer.
        # Register their identity and native selectors without triggering
        # autoloads or retaining native state in the Wasm heap.
        CONSTANTS.bind_call(::OpenSSL,false).each do |name|
          next if AUTOLOAD.bind_call(::OpenSSL,name,false)
          value = CONST_GET.bind_call(::OpenSSL,name,false)
          token(value) if Module === value
        end
      end
      @extensions << {irep: id, pc: pc, feature: extension_name(dest), path: dest, loaded: loaded}
      loaded
    when :autoload?
      if Module === obj && (1..2).cover?(args.length) && (String === args.first || Symbol === args.first)
        name = args.first.to_sym
        pending = @autoloads[[obj,name]]
        return pending.last if pending && !CONST_DEFINED.bind_call(obj,name,false)
      end
      SEND.bind_call(obj,key,*args,&block)
    when :const_defined?, :const_get
      return SEND.bind_call(obj,key,*args,&block) unless Module === obj && !@autoloads.empty? &&
        (String === args.first || Symbol === args.first) && (1..2).cover?(args.size)
      source = args.first.to_s
      inherit = args.fetch(1,true)
      owner = source.start_with?('::') ? Object : obj
      parts = source.delete_prefix('::').split('::')
      parts.each_with_index do |part,index|
        name = part.to_sym
        if key == :const_defined?
          return false unless @autoloads.key?([owner,name]) || CONST_DEFINED.bind_call(owner,name,inherit)
          return true if index == parts.length-1
        end
        owner = constant(owner,name,inherit)
      end
      owner
    when :deprecate_constant
      regular = args.reject { |name| @autoloads.key?([obj,name.to_sym]) }
      SEND.bind_call(obj,key,*regular) unless regular.empty?
      obj
    when :autoload
      obj = Object if obj.equal?(@main)
      @autoloads[[obj,args.first.to_sym]] = [path,args.last]
      nil
    when :load
      raise LoadError, 'wrapped load is not supported' if args[1]
      file = feature(path,args.first)
      send(:"f#{ROOTS.fetch(file)}", @main, [Object])
      true
    when :ruby2_keywords
      args.each { |name| @ruby2[[obj,name.to_sym]] = true }
      obj
    when :lambda then block
    when :block_given? then !!blk
    when :define_method, :define_singleton_method
      body = args[1] || block
      if (meta = @closures[body])
        child,lexical,up = meta
        type = key == :define_method ? obj : obj.singleton_class
        name = args.first.to_sym
        rt = self
        SEND.bind_call(type,:define_method,name) do |*a,**k,&b|
          rt.send(:"f#{child}",self,lexical,up,a,k,b,[type,name])
        end
        apply_visibility(type,name) if key == :define_method
        register_method(id,pc,type,name,child,lexical,body)
        name
      else
        name = SEND.bind_call(obj,key,*args,&block)
        if Proc === body && @eval_contexts.key?(ISEQ.of(body))
          target = key == :define_method ? obj : obj.singleton_class
          @eval_selectors[name] = true
          @eval_methods[INSTANCE_METHOD.bind_call(target,name)] = PROC_BINDING.bind_call(body)
        elsif UnboundMethod === body
          target = key == :define_method ? obj : obj.singleton_class
          entry = @unbound[body]
          (@definitions[token(target)] ||= {})[name] = entry if entry
          copy_generated(body.owner,body.name,target,name)
          if @module_function[target]
            target.send(:module_function,name)
            (@definitions[token(target.singleton_class)] ||= {})[name] = entry if entry
            copy_generated(target,name,target.singleton_class,name)
          end
        end
        name
      end
    when :super
      type,name = mid
      type.instance_method(name).bind(obj).super_method.call(*args,**kw,&block)
    when :private,:public,:protected,:module_function
      if args.empty?
        @visibility[obj] = key == :module_function ? :private : key
        @module_function[obj] = key == :module_function
        nil
      else
        SEND.bind_call(obj,key,*args)
      end
    else
      SEND.bind_call(obj,key,*args,**kw,&block)
    end
  end
end
