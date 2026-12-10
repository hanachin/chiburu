# Struct's Ruby layer shares the ordinary object, Array, Hash and closure APIs.
class Struct
  @__chiburu_root_class=self
  def self.__chiburu_root_class?;instance_variable_get(:@__chiburu_root_class)==self;end
  include Enumerable
  def self.new(*names, **options, &body)
    unless __chiburu_root_class?
      object=allocate
      object.__send__(:initialize, *names, **options)
      return object
    end
    label=nil
    if names[0].__core_type(String)
      label=names.shift
    elsif names[0].__core_nil
      names.shift
    end
    members=[]
    names.each do |name|
      raise TypeError unless name.__core_type(String) || name.__core_type(Symbol)
      name=name.to_sym
      raise ArgumentError, 'duplicate member' if members.include?(name)
      members << name
    end
    klass=Class.new(self)
    klass.instance_variable_set(:@__members,members.freeze)
    klass.instance_variable_set(:@__keyword_init,options[:keyword_init])
    members.each_with_index do |name,index|
      klass.__send__(:define_method,name) { @__values && @__values[index] }
      klass.__send__(:define_method,(name.to_s+'=').to_sym) do |value|
        raise FrozenError if __core_frozen
        @__values[index]=value
      end
    end
    const_set(label,klass) if label
    klass.class_eval(&body) if body
    klass
  end
  def self.members
    names=@__members
    return superclass.members unless names
    names.dup
  end
  def self.keyword_init?;@__keyword_init;end
  def initialize(*values, **keywords)
    names=members
    keyword_option=self.class.keyword_init?
    keyword_mode=keyword_option != false && (!keywords.empty? || !keyword_option.__core_nil)
    if keyword_mode
      raise ArgumentError unless values.empty?
      unknown=keywords.keys.reject{|name|names.include?(name)}
      unless unknown.empty?
        labels=unknown.map(&:to_s)
        message=labels.size==1 ? "unknown keyword: #{labels[0]}" : "unknown keywords: #{labels.join(', ')}"
        raise ArgumentError, message
      end
      @__values=names.map{|name|keywords[name]}
    else
      # With keyword_init: false, Ruby 3 keyword syntax is still one positional
      # Hash at the Struct boundary.
      values=values+[keywords] unless keywords.empty?
      raise ArgumentError if values.size>names.size
      @__values=values+Array.new(names.size-values.size)
    end
    self
  end
  def members;self.class.members;end
  def size;members.size;end
  alias length size
  def values;@__values.dup;end
  alias to_a values
  alias deconstruct values
  def each(&block)
    return to_enum(:each) unless block
    @__values.each{|value|block.call(value)}
    self
  end
  def each_pair(&block)
    return to_enum(:each_pair) unless block
    members.each_with_index{|name,index|block.call(name,@__values[index])}
    self
  end
  def [](name)
    if name.__core_type(Integer)
      raise IndexError if name>=size || name < -size
      return @__values[name]
    end
    raise TypeError unless name.__core_type(String) || name.__core_type(Symbol)
    name=name.to_sym if name.__core_type(String)
    index=members.index(name)
    raise NameError unless index
    @__values[index]
  end
  def []=(name,value)
    raise FrozenError if __core_frozen
    if name.__core_type(Integer)
      raise IndexError if name>=size || name < -size
      return @__values[name]=value
    end
    raise TypeError unless name.__core_type(String) || name.__core_type(Symbol)
    name=name.to_sym if name.__core_type(String)
    index=members.index(name)
    raise NameError unless index
    @__values[index]=value
  end
  def dig(name,*rest)
    value=self[name]
    rest.empty? || value.__core_nil ? value : value.dig(*rest)
  end
  def to_h(&block)
    result={}
    each_pair do |key,value|
      if block
        pair=block.call(key,value)
        raise TypeError unless pair.__core_type(Array)
        raise ArgumentError unless pair.size==2
        result[pair[0]]=pair[1]
      else
        result[key]=value
      end
    end
    result
  end
  def ==(other)
    other.class==self.class && @__values==other.instance_variable_get(:@__values)
  end
  def eql?(other)
    other.class==self.class && @__values.eql?(other.instance_variable_get(:@__values))
  end
  def hash;[self.class,@__values].hash;end
  def initialize_copy(other)
    raise TypeError unless other.class==self.class
    @__values=other.instance_variable_get(:@__values).dup
    self
  end
  def values_at(*selectors)
    # Keep Array#values_at's Range expansion and implicit to_int conversion.
    # mruby's Struct API additionally reports a direct out-of-range integer as
    # IndexError, so validate only those selectors before delegating.
    selectors.each do |selector|
      next unless selector.__core_type(Integer)
      raise IndexError if selector>=size || selector < -size
    end
    @__values.values_at(*selectors)
  end
  def deconstruct_keys(keys)
    result=to_h
    keys ? result.slice(*keys) : result
  end
end

# Compiler-owned Struct formatting. Only value.inspect and class metadata
# retrieval cross into ordinary Ruby dispatch; storage and text assembly do not.
class Struct
  # @rbs () -> String
  def inspect
    guard=$__chiburu_struct_inspect_guard
    unless guard.__core_type(Array)
      guard=[]
      $__chiburu_struct_inspect_guard=guard
    end
    key=object_id
    index=0
    recursive=false
    while index < guard.__core_array_length
      if guard.__core_array_get(index).__core_identity(key)
        recursive=true
        break
      end
      index+=1
    end
    if recursive
      name=self.class.name
      if name.__core_nil
        original=self.class.inspect
        name=''
        index=0
        address=false
        previous=-1
        while index < original.__core_string_bytesize
          byte=original.__core_string_byte(index)
          piece=original.__core_string_slice(index,1)
          if previous==48 && byte==120
            address=true
          elsif address
            if byte>=65 && byte<=70
              piece=''.__core_string_chr(byte+32)
            elsif !(byte>=48 && byte<=57)
              address=false
            end
          end
          name=name.__core_string_add(piece)
          previous=byte
          index+=1
        end
      end
      return '#<struct '.__core_string_add(name).__core_string_add(':...>')
    end
    guard.__core_array_push(key)
    begin
      name=self.class.name
      text='#<struct '
      text=text.__core_string_add(name).__core_string_add(' ') unless name.__core_nil
      names=members
      index=0
      while index < names.__core_array_length
        text=text.__core_string_add(', ') if index>0
        member=names.__core_array_get(index)
        # The application object's inspect is an intentional reentry boundary.
        value=@__values.__core_array_get(index).inspect
        text=text.__core_string_add(member.__core_symbol_text).__core_string_add('=').__core_string_add(value)
        index+=1
      end
      text.__core_string_add('>')
    ensure
      # Keep the shared Array identity across nested inspection and exceptions.
      copy=[]
      index=0
      limit=guard.__core_array_length-1
      while index < limit
        copy.__core_array_push(guard.__core_array_get(index))
        index+=1
      end
      guard.__core_array_replace(copy)
    end
  end
  alias to_s inspect
end
