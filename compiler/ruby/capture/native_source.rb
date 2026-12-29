# frozen_string_literal: true

module ::NativeRiteRuntime
  # The physical stack is authoritative for recursion, unwinding and block
  # callbacks. Translate it only when guest code asks for its callers.
  KERNEL_SINGLETON = Kernel.singleton_class
  CALLERS = Kernel.method(:caller_locations)
  IS_SINGLETON = Module.instance_method(:singleton_class?)
  ATTACHED = Class.instance_method(:attached_object)
  MODULE_LABEL = Module.instance_method(:to_s)
  @source_owners = {}
  @generated_origins = {}

  # Each call to caller_locations returns fresh Location objects. Keep their
  # native class and give only these objects the guest view of their frames.
  module SourceLocation
    attr_reader :path, :lineno, :label, :base_label
    alias absolute_path path

    def locate(file, line, label, base)
      @path, @lineno, @label, @base_label = file, line, label, base
      self
    end

    def to_s
      "#{path}:#{lineno}:in '#{label}'"
    end

    def inspect
      to_s.inspect
    end
  end

  def original_definition(callable)
    id = case callable
    when Method, UnboundMethod
      body = Method === callable ? callable.unbind : callable
      @method_bodies[body] || @unbound[body]&.fetch(:irep)
    when Proc
      @closures[callable]&.first
    end
    frame = SOURCE_FRAMES[id]
    return unless frame
    ENTERED[['definition', id]] = true if defined?(ENTERED)
    [SOURCE_PATHS.fetch(frame.first), frame.last.first.last]
  end

  def source_label(id, parent, depth)
    owner, selector = @source_owners[parent || id]
    if selector
      base = selector.to_s
      # Formatting the stack must not invoke the application's to_s.
      label = if IS_SINGLETON.bind_call(owner)
        target = ATTACHED.bind_call(owner)
        Module === target ? "#{MODULE_LABEL.bind_call(target)}.#{base}" : base
      else
        "#{MODULE_LABEL.bind_call(owner)}##{base}"
      end
    elsif owner
      label = base = if IS_SINGLETON.bind_call(owner)
        'singleton class'
      else
        kind = Class === owner ? 'class' : 'module'
        "<#{kind}:#{NAME.bind_call(owner)&.split('::')&.last}>"
      end
    else
      label = base = '<top (required)>'
    end
    if parent
      prefix = depth == 1 ? 'block' : "block (#{depth} levels)"
      label = "#{prefix} in #{label}"
    end
    [label, base]
  end

  def source_frame(location)
    name = location.base_label
    return unless name.start_with?('f') && /\Af\d+\z/.match?(name)
    id = name[1..].to_i
    root, parent, depth, changes = SOURCE_FRAMES[id]
    return unless changes
    file, start = @generated_origins[id] ||= METHOD.bind_call(self, name).source_location
    return unless location.path == file
    offset = location.lineno - start
    # The enclosing catch and the Ruby method itself share a base label.
    # Only the block executing an instruction has a mapped source line.
    return if offset < changes.first.first
    index = changes.bsearch_index { |generated, _| generated > offset } || changes.length
    line = changes[index - 1].last
    ENTERED[['caller', id, line]] = true if defined?(ENTERED)
    [SOURCE_PATHS.fetch(root), line, *source_label(id, parent, depth)]
  end

  def source_callers(key, *args)
    stack = CALLERS.call(1)
    frames = []
    native = nil
    stack.each_with_index do |location, i|
      if (source = source_frame(location))
        if native
          label, base = native.label, native.base_label
          frames << native.extend(SourceLocation).locate(source[0], source[1], label, base)
          native = nil
        end
        frames << location.extend(SourceLocation).locate(*source)
      elsif location.path == __FILE__ && location.lineno == stack[i + 1]&.lineno &&
            stack[i + 1].base_label == 'bind_call' &&
            stack[i + 2]&.base_label == 'dispatch'
        # A native method such as Array#map called a guest block. It
        # belongs to the original send site, not the dispatch helper.
        native = location
      end
    end
    selected = source_slice(frames, *args)
    key == :caller ? selected&.map!(&:to_s) : selected
  end

  def source_slice(frames, start=1, length=nil)
    return frames[start] if Range === start && length.nil?
    start = source_index(start)
    raise ArgumentError, "negative level (#{start})" if start < 0
    return frames[start..] if length.nil?
    length = source_index(length)
    raise ArgumentError, "negative size (#{length})" if length < 0
    return [] if length.zero?
    frames[start, length]
  end

  def source_index(value)
    return value if Integer === value
    converted = Integer.try_convert(value)
    return converted if converted
    raise TypeError, "no implicit conversion of #{TYPE.bind_call(value)} into Integer"
  end
end
