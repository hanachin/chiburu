# Internal Struct methods. Native storage uses the existing bounded ivar table.
def __struct_each
  return enum_for(:each) unless block_given?
  i = 0
  while i < size
    yield self[i]
    i += 1
  end
  self
end

def __struct_each_pair
  return enum_for(:each_pair) unless block_given?
  names = members
  i = 0
  while i < size
    yield names[i], self[i]
    i += 1
  end
  self
end

def __struct_select
  return enum_for(:select) unless block_given?
  out = []
  i = 0
  while i < size
    value = self[i]
    out << value if yield value
    i += 1
  end
  out
end

def __struct_equal(other)
  return true if equal?(other)
  return false unless self.class == other.class
  i = 0
  while i < size
    return false unless self[i] == other[i]
    i += 1
  end
  true
end

def __struct_inspect
  return __vm_struct_text(0) + __vm_struct_text(1) if __vm_struct_inspecting(true)
  begin
    text = __vm_struct_text(0)
    names = members
    i = 0
    while i < size
      text += __vm_struct_text(2) if i > 0
      text += names[i].to_s + __vm_struct_text(3) + self[i].inspect
      i += 1
    end
    text + __vm_struct_text(4)
  ensure
    __vm_struct_inspecting(false)
  end
end

def __struct_dig(key, *rest)
  value = self[key]
  return value if rest.empty? || value.nil?
  raise TypeError unless value.respond_to?(:dig)
  value.dig(*rest)
end

def __struct_values_at(*keys)
  out = []
  i = 0
  while i < keys.size
    out << self[keys[i]]
    i += 1
  end
  out
end
