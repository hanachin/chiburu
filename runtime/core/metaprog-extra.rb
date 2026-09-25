# Keep Ruby call/exception semantics when callbacks mutate the method table.
def __core_remove_methods(*names)
  names.each do |name|
    symbol = __vm_remove_method_one(name)
    method_removed(symbol)
  end
  self
end

def __core_undef_methods(*names)
  names.each do |name|
    symbol = __vm_undef_method_one(name)
    method_undefined(symbol)
  end
  nil
end
