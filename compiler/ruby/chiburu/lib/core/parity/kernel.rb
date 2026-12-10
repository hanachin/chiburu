module Kernel
  # MRI exposes both spellings; keep the forwarding method in the shared
  # Kernel layer so native and guest receivers construct the same descriptor.
  def enum_for(*args, &block)
    to_enum(*args, &block)
  end

  # Internal helpers used by case splats and ARYCAT; caller keeps original opcode.
  def __case_eqq(value)
    return false if __core_identity(nil)
    if __core_type(Array)
      values = self
    elsif respond_to?(:to_a)
      values = to_a
      return self === value if values.__core_nil
      raise TypeError unless values.__core_type(Array)
    else
      return !!(self === value)
    end
    i = 0
    size = values.length
    while i < size
      return true if values[i] === value
      i += 1
    end
    false
  end

  def Array(value=nil)
    return [] if value.__core_nil
    return value if value.__core_type(Array)
    if value.respond_to?(:to_ary)
      converted=value.to_ary
      unless converted.__core_nil
        raise TypeError unless converted.__core_type(Array)
        return converted
      end
    end
    if value.respond_to?(:to_a)
      converted=value.to_a
      raise TypeError unless converted.__core_type(Array)
      return converted
    end
    [value]
  end
  def Hash(value)
    return value if value.__core_type(Hash)
    return {} if value.__core_nil || value==[]
    raise TypeError unless value.respond_to?(:to_hash)
    converted=value.to_hash
    raise TypeError unless converted.__core_type(Hash)
    converted
  end
  def String(value)
    if value.respond_to?(:to_str)
      converted=value.to_str
      return converted if converted.__core_type(String)
      raise TypeError unless converted.__core_nil
    end
    converted=value.to_s
    raise TypeError unless converted.__core_type(String)
    converted
  end
  def tap
    yield self
    self
  end
  def then
    return to_enum(:then) unless __core_block_given
    yield self
  end
  alias yield_self then
  # Kernel#=~ is intentionally dispatched through the receiver so overrides remain visible.
  def !~(other); !(self =~ other); end
  def itself;self;end
  def loop
    return to_enum(:loop) unless __core_block_given
    begin
      while true;yield;end
    rescue StopIteration=>exception
      exception.result
    end
  end
  def `(command)
    raise NotImplementedError,'external commands are not available'
  end
end
class Object
  def fail(*arguments)
    raise(*arguments)
  end

  include Kernel
end
class NilClass
  def &(other);false;end
  def |(other);!!other;end
  def ^(other);!!other;end
  def to_a;[];end
  def to_h;{};end
  def to_i;0;end
  def to_f;0.0;end
end
class FalseClass
  def &(other);false;end
  def |(other);!!other;end
  def ^(other);!!other;end
end
class TrueClass
  def &(other);!!other;end
  def |(other);true;end
  def ^(other);!other;end
end
