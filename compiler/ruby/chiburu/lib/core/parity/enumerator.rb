# Adapted from previous Rust Chiburu runtime/core/enumerator-extra.rb.
# Native Enumerators retain the receiver, method, arguments, and suspension.
class Enumerator
  include Enumerable
  def self.new(*args, &block)
    if block
      Enumerator::Generator.new(&block).to_enum(:each)
    else
      raise ArgumentError if args.empty?
      target=args.shift
      method=args.empty? ? :each : args.shift
      target.to_enum(method,*args)
    end
  end
  def each(*args,&block)
    __enum_each(*args,&block)
  end
  # Keep the internal call behind the VM primitive: callers may override
  # #each, while Enumerator's own higher level methods must dispatch normally.
  def inspect
    target=__enum_target
    method=__enum_method
    arguments=__enum_arguments
    suffix=arguments.empty? ? '' : "(#{arguments.map{|value|value.inspect}.join(', ')})"
    "#<#{self.class}: #{target.inspect}:#{method}#{suffix}>"
  end
  def +(other)
    Chain.new(self,other)
  end
  def with_index(offset=0,&block)
    return to_enum(:with_index,offset) unless block
    offset=0 if offset.__core_nil
    offset=offset.__to_int unless offset.__core_type(Integer)
    each do |*values|
      value=values.size==1 ? values[0] : values.empty? ? nil : values
      result=block.call(value,offset)
      offset+=1
      result
    end
  end
  def each_with_index(&block);with_index(0,&block);end
  def with_object(object,&block)
    return to_enum(:with_object,object) unless block
    each{|*values|block.call(values.size==1 ? values[0] : values.empty? ? nil : values,object)}
    object
  end
  alias each_with_object with_object
  def feed(value);__enum_feed(value);end
  def rewind
    target=__enum_target
    target.rewind if target.respond_to?(:rewind)
    __enum_rewind
  end
  def size
    target=__enum_target
    target.size if target.respond_to?(:size)
  end
  def self.produce(*args,&block)
    raise ArgumentError if !block || args.size>1
    new do |y|
      value=args[0]
      y.yield(value) unless args.empty?
      begin
        while true
          value=block.call(value)
          y.yield(value)
        end
      rescue StopIteration
      end
    end
  end
  class Generator
    include Enumerable
    def initialize(&block)
      raise TypeError unless block
      @__enum_proc=block
    end
    def each(*args,&block)
      @__enum_proc.call(Enumerator::Yielder.new(&block),*args)
    end
  end
  class Yielder
    def initialize(&block)
      raise LocalJumpError unless block
      @__enum_proc=block
    end
    def yield(*args);@__enum_proc.call(*args);end
    def <<(*args);self.yield(*args);self;end
  end

  class Lazy < Enumerator
    class TraversalFinished < Exception;end
    def self.new(*args,&operation)
      instance=allocate
      instance.__send__(:initialize,*args,&operation)
      instance
    end
    def initialize(source,size=nil,&operation)
      raise ArgumentError unless operation
      @source=source;@size=size;@operation=operation;@factory=nil
    end
    def self.__transform(source,&factory)
      instance=new(source){|y,*values|y.yield(*values)}
      instance.__send__(:__factory=,factory)
      instance
    end
    def __factory=(factory);@factory=factory;end
    def each(*args,&block)
      return to_enum(:each,*args) unless block
      operation=@factory ? @factory.call : @operation
      y=Enumerator::Yielder.new(&block)
      begin
        @source.each(*args){|*values|operation.call(y,*values)}
      rescue Enumerator::Lazy::TraversalFinished
      end
      self
    end
    def map(&block)
      raise ArgumentError unless block
      self.class.new(self){|y,*values|y.yield(block.call(*values))}
    end
    alias collect map
    def select(&block)
      raise ArgumentError unless block
      self.class.new(self){|y,*values|y.yield(*values) if block.call(*values)}
    end
    alias find_all select
    alias filter select
    def reject(&block)
      raise ArgumentError unless block
      self.class.new(self){|y,*values|y.yield(*values) unless block.call(*values)}
    end
    def grep(pattern,&block)
      self.class.new(self){|y,*values|v=values.size==1 ? values[0] : values;y.yield(block ? block.call(v) : v) if pattern===v}
    end
    def grep_v(pattern,&block)
      self.class.new(self){|y,*values|v=values.size==1 ? values[0] : values;y.yield(block ? block.call(v) : v) unless pattern===v}
    end
    def drop(count)
      count=count.__to_int;raise ArgumentError if count<0
      self.class.__transform(self) do
        seen=0
        ->(y,*values){if seen<count;seen+=1;else;y.yield(*values);end}
      end
    end
    def take(count)
      count=count.__to_int;raise ArgumentError if count<0
      self.class.__transform(self) do
        seen=0
        ->(y,*values){raise Enumerator::Lazy::TraversalFinished if seen>=count;y.yield(*values);seen+=1;raise Enumerator::Lazy::TraversalFinished if seen>=count}
      end
    end
    def drop_while(&block)
      raise ArgumentError unless block
      self.class.__transform(self) do
        dropping=true
        ->(y,*values){if dropping && block.call(*values);else;dropping=false;y.yield(*values);end}
      end
    end
    def take_while(&block)
      raise ArgumentError unless block
      self.class.new(self){|y,*values|raise Enumerator::Lazy::TraversalFinished unless block.call(*values);y.yield(*values)}
    end
    def flat_map(&block)
      raise ArgumentError unless block
      self.class.new(self) do |y,*values|
        value=block.call(*values)
        ary=value.__core_type(Array) ? value : value.__array_try_to_ary
        if ary
          ary.each{|entry|y.yield(entry)}
        elsif value.__core_type(Enumerator::Lazy)
          value.each{|*entry|y.yield(*entry)}
        else
          y.yield(value)
        end
      end
    end
    alias collect_concat flat_map
    def uniq(&block)
      self.class.__transform(self) do
        seen={}
        ->(y,*values){v=values.size==1 ? values[0] : values;key=block ? block.call(v) : v;unless seen.key?(key);seen[key]=true;y.yield(*values);end}
      end
    end
    def force;entries;end
    alias to_a force
    def size;@size.respond_to?(:call) ? @size.call : @size;end
    def lazy;self;end
  end

  class Chain
    include Enumerable
    def self.new(*enumerables)
      instance=allocate
      instance.__send__(:initialize,*enumerables)
      instance
    end
    def initialize(*enumerables)
      @enumerables=enumerables.freeze
      @position=-1
    end
    def each(&block)
      return to_enum(:each) unless block
      i=0
      while i<@enumerables.size
        @position=i
        @enumerables[i].each(&block)
        i+=1
      end
      self
    end
    def size
      total=0
      @enumerables.each do |enumerable|
        return nil unless enumerable.respond_to?(:size)
        n=enumerable.size
        return nil if n.__core_nil
        total+=n
      end
      total
    end
    def rewind
      while @position>=0 && @position<@enumerables.size
        enumerable=@enumerables[@position]
        enumerable.rewind if enumerable.respond_to?(:rewind)
        @position-=1
      end
      self
    end
    def +(other);self.class.new(self,other);end
    def inspect;"#<#{self.class}: #{@enumerables.inspect}>";end
  end
end

module Enumerable
  def lazy;Enumerator::Lazy.new(self){|y,*values|y.yield(*values)};end
  def chain(*others);Enumerator::Chain.new(self,*others);end
end
class StopIteration
  def result;__enum_stop_result;end
end
