# Internal IREP indices 223..227. Conversion rules follow mruby 4.0.0.
def __kernel_array(value)
  return value if Array===value
  if value.respond_to?(:to_a)
    converted=value.to_a
    return converted if Array===converted
  end
  [value]
end

def __kernel_hash(value)
  return value if Hash===value
  return {} if value==nil || (Array===value && value.empty?)
  raise TypeError
end

def __kernel_string(value)
  return value if String===value
  converted=value.to_s
  raise TypeError unless String===converted
  converted
end

def __kernel_integer(value,*bases)
  raise ArgumentError if bases.length>1
  base=bases.empty? ? 0 : bases[0]
  raise TypeError unless Integer===base
  return __vm_kernel_parse_integer(value,base) if String===value
  unless base==0
    raise ArgumentError if value==nil || Integer===value || Float===value
    return __vm_kernel_parse_integer(String(value),base)
  end
  return value if Integer===value
  return value.to_i if Float===value
  raise TypeError
end

def __kernel_float(value)
  return value if Float===value
  return __vm_kernel_parse_float(value) if String===value
  return value.to_f if Integer===value
  raise TypeError
end
