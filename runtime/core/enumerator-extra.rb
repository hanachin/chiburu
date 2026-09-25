# Selected Enumerator bodies. Suspension is implemented by bounded VM contexts.
# @enumerator initialize
def __enumerator_initialize(*args, &block)
  if block
    @__enum_target = Enumerator::Generator.new(&block)
    @__enum_method = :each
    @__enum_args = []
  else
    raise ArgumentError if args.empty?
    @__enum_target = args.shift
    @__enum_method = args.empty? ? :each : args.shift
    @__enum_args = args
  end
  @__enum_started = false
  @__enum_done = false
  @__enum_look = nil
  @__enum_feed = nil
end
# @enumerator each
def __enumerator_each(*args, &block)
  object = self
  unless args.empty?
    object = dup
    object.instance_variable_set(:@__enum_args, @__enum_args + args)
  end
  return object unless block
  # mruby 4.0.0 calls the original receiver in the block form.
  @__enum_target.__send__(@__enum_method, *@__enum_args, &block)
end
# @enumerator initialize_copy
def __enumerator_copy(other)
  raise TypeError if other.instance_variable_get(:@__enum_started)
  self
end
# @enumerator with_index
def __enumerator_with_index(offset=0, &block)
  return to_enum(:with_index, offset) unless block
  offset = 0 if offset.nil?
  unless Integer === offset
    raise TypeError unless offset.respond_to?(:to_int)
    offset = offset.to_int
    raise TypeError unless Integer === offset
  end
  each do |*values|
    value = values.length == 1 ? values[0] : values.empty? ? nil : values
    result = block.call(value, offset)
    offset += 1
    result
  end
end
# @enumerator each_with_index
def __enumerator_each_with_index(&block)
  with_index(0, &block)
end
# @enumerator with_object each_with_object
def __enumerator_with_object(object, &block)
  return to_enum(:with_object, object) unless block
  each { |*values| block.call(values.length == 1 ? values[0] : values.empty? ? nil : values, object) }
  object
end
# @enumerator to_a entries
def __enumerator_to_a
  result = []
  each { |*values| result << (values.length == 1 ? values[0] : values.empty? ? nil : values) }
  result
end
# @enumerator inspect
def __enumerator_inspect
  result = :'#<Enumerator: '.to_s + @__enum_target.inspect + :':'.to_s + @__enum_method.to_s
  result += :'('.to_s + @__enum_args.join(:', '.to_s) + :')'.to_s unless @__enum_args.empty?
  result + :'>'.to_s
end
# @enumerator size
def __enumerator_size
  @__enum_target.size if @__enum_target.respond_to?(:size)
end
# @enumerator next_values
def __enumerator_next_values
  if @__enum_look
    result = @__enum_look
    @__enum_look = nil
    return result
  end
  raise @__enum_stop if @__enum_done
  first = !@__enum_started
  unless @__enum_started
    @__enum_runner = proc do
      begin
        result = each { |*values| __vm_enum_yield(values) }
        __vm_enum_finish(result, false)
      rescue Exception => error
        __vm_enum_finish(error, true)
      end
    end
    @__enum_started = true
  end
  result = __vm_enum_resume(@__enum_runner, @__enum_feed)
  @__enum_feed = nil unless first
  if result[0]
    @__enum_done = true
    @__enum_stop = result[2] ? result[1] : __vm_enum_stop(result[1])
    raise @__enum_stop
  end
  result[1]
end
# @enumerator next
def __enumerator_next
  values = next_values
  values.length == 1 ? values[0] : values.empty? ? nil : values
end
# @enumerator peek_values
def __enumerator_peek_values
  @__enum_look = next_values unless @__enum_look
  @__enum_look.dup
end
# @enumerator peek
def __enumerator_peek
  values = peek_values
  values.length == 1 ? values[0] : values.empty? ? nil : values
end
# @enumerator feed
def __enumerator_feed(value)
  raise TypeError if @__enum_feed
  @__enum_feed = value
  nil
end
# @enumerator rewind
def __enumerator_rewind
  @__enum_target.rewind if @__enum_target.respond_to?(:rewind)
  __vm_enum_reset
  @__enum_started = false
  @__enum_done = false
  @__enum_look = nil
  @__enum_feed = nil
  self
end
# @generator initialize
def __generator_initialize(&block)
  raise TypeError unless block
  @__enum_proc = block
end
# @generator each
def __generator_each(*args, &block)
  @__enum_proc.call(Enumerator::Yielder.new(&block), *args)
end
# @yielder initialize
def __yielder_initialize(&block)
  raise LocalJumpError unless block
  @__enum_proc = block
end
# @yielder yield
def __yielder_yield(*args)
  @__enum_proc.call(*args)
end
# @yielder <<
def __yielder_push(*args)
  self.yield(*args)
  self
end
# @enumerator_class produce
def __enumerator_produce(*args, &block)
  raise ArgumentError if !block || args.length > 1
  Enumerator.new do |y|
    value = args[0]
    y.yield(value) unless args.empty?
    begin
      while true
        value = block.call(value)
        y.yield(value)
      end
    rescue StopIteration
      nil
    end
  end
end
# @helper __vm_enum_wrap
def __enumerator_wrap(method=:each, *args)
  Enumerator.new(self, method, *args)
end
# @enumerable zip
def __enumerator_zip(*args, &block)
  enums = args.map do |arg|
    raise TypeError unless arg.respond_to?(:each)
    arg.to_enum(:each)
  end
  result = block ? nil : []
  each do |*values|
    row = [values.length == 1 ? values[0] : values.empty? ? nil : values]
    enums.each do |other|
      begin
        row << other.next
      rescue StopIteration
        row << nil
      end
    end
    block ? block.call(row) : result.push(row)
  end
  result
end
# @enumerable chunk
def __enumerator_chunk(&block)
  return to_enum(:chunk) unless block
  source = self
  Enumerator.new do |y|
    previous = nil
    group = []
    source.each do |element|
      key = block.call(element)
      if key == :_alone
        y.yield([previous, group]) unless group.empty?
        y.yield([key, [element]])
        previous = nil; group = []
      elsif key.nil? || key == :_separator
        y.yield([previous, group]) unless group.empty?
        previous = nil; group = []
      elsif key == previous
        group << element
      else
        raise RuntimeError if Symbol === key && key.to_s[0] == :'_'.to_s
        y.yield([previous, group]) unless group.empty?
        previous = key; group = [element]
      end
    end
    y.yield([previous, group]) unless group.empty?
  end
end
# @enumerable chunk_while
def __enumerator_chunk_while(&block)
  source = self
  Enumerator.new do |y|
    previous = nil; group = []
    source.each do |element|
      if !group.empty? && !block.call(previous, element)
        y.yield(group)
        group = []
      end
      group << element
      previous = element
    end
    y.yield(group) unless group.empty?
  end
end
# @helper loop
def __enumerator_loop
  begin
    while true
      yield
    end
  rescue StopIteration => error
    error.result
  end
end
