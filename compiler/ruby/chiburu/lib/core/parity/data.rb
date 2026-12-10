# Immutable value records; member values retain their own mutability.
class Data
  @__chiburu_root_class=self
  def self.__chiburu_root_class?;instance_variable_get(:@__chiburu_root_class)==self;end
  def self.define(*names,&body)
    raise NoMethodError unless __chiburu_root_class?
    members=[]
    names.each do |name|
      raise TypeError unless name.__core_type(String) || name.__core_type(Symbol)
      name=name.to_sym
      raise ArgumentError, 'duplicate member' if members.include?(name)
      members << name
    end
    klass=Class.new(self)
    klass.instance_variable_set(:@__members,members.freeze)
    members.each do |name|
      klass.__send__(:define_method,name) { @__values && @__values[name] }
    end
    klass.class_eval(&body) if body
    klass
  end
  def self.members
    return superclass.members unless @__members
    @__members.dup
  end
  def self.respond_to?(name,include_private=false)
    return false if (__chiburu_root_class? && name==:new) || (!__chiburu_root_class? && name==:define)
    super
  end
  def self.new(*values,**keywords)
    raise NoMethodError if __chiburu_root_class?
    names=members
    if keywords.empty?
      raise ArgumentError unless values.size==names.size
      keywords={}
      names.each_with_index{|name,index|keywords[name]=values[index]}
    else
      raise ArgumentError unless values.empty? && keywords.size==names.size
      names.each{|name|raise ArgumentError unless keywords.key?(name)}
    end
    object=allocate
    object.__send__(:initialize,keywords)
    object.freeze
  end
  def initialize(values)
    @__values={}
    self.class.members.each{|name|@__values[name]=values[name]}
    self
  end
  def members;self.class.members;end
  def to_h(&block)
    raise TypeError unless @__values
    return @__values.dup unless block
    result={}
    @__values.each do |key,value|
      pair=block.call(key,value)
      raise TypeError unless pair.__core_type(Array)
      raise ArgumentError unless pair.size==2
      result[pair[0]]=pair[1]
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
    @__values=other.instance_variable_get(:@__values)&.dup
    freeze
  end
  # @rbs () -> String
  def inspect
    raise TypeError unless @__values
    guard=($__chiburu_data_inspect_guard ||= [])
    index=0
    key=object_id
    while index < guard.__core_array_length
      return '#<data ...>' if guard.__core_array_get(index).__core_identity(key)
      index+=1
    end
    guard.__core_array_push(key)
    begin
      name=self.class.name
      text='#<data '
      text=text.__core_string_add(name).__core_string_add(' ') if name
      names=self.class.members
      index=0
      while index < names.__core_array_length
        text=text.__core_string_add(', ') if index>0
        member=names.__core_array_get(index)
        value=@__values.__core_hash_get(member).inspect
        text=text.__core_string_add(member.__core_symbol_text).__core_string_add('=').__core_string_add(value)
        index+=1
      end
      text.__core_string_add('>')
    ensure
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
  def deconstruct_keys(keys)
    result=to_h
    keys ? result.slice(*keys) : result
  end
  def with(**changes)
    values=to_h
    changes.each{|key,value|values[key]=value}
    self.class.new(**values)
  end
end
