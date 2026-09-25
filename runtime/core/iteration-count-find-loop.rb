# Internal bodies, dispatched only for Array#each / Integer#times.
def __core_array_each
  i = 0
  while i < self.__vm_iter_size
    if self.__vm_iter_hash
      yield [self.__vm_iter_key(i), self.__vm_iter_get(i)]
    else
      yield self.__vm_iter_get(i)
    end
    i += 1
  end
  self
end

def __core_integer_times
  i = 0
  while i < self
    yield i
    i += 1
  end
  self
end

# Array-backed collection bodies; generic Enumerable integration is separate.
def __core_array_map
  result = []
  i = 0
  while i < self.__vm_iter_size
    result.push(yield self.__vm_iter_get(i))
    i += 1
  end
  result
end

def __core_array_sum(initial = 0)
  total = initial
  i = 0
  while i < self.__vm_iter_size
    value = self.__vm_iter_get(i)
    value = yield value if block_given?
    total = total + value
    i += 1
  end
  total
end

# Array#count with no positional arguments; optional predicate block.
def __core_array_count
  total = 0
  i = 0
  while i < self.size
    if !block_given? || (yield self[i])
      total += 1
    end
    i += 1
  end
  total
end

# Array#find with an optional fallback callable.
def __core_array_find(ifnone = nil)
  i = 0
  found = false
  result = nil
  while !found && i < self.size
    value = self[i]
    if yield value
      result = value
      found = true
    end
    i += 1
  end
  !found && ifnone ? ifnone.call : result
end

def __vm_loop
  while true
    yield
  end
end
