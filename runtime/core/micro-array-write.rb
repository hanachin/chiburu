# Executable specification only. __p_* calls are trusted primitive placeholders.
# Public dispatch, arity and keywords are validated by the existing caller.
def __micro_array_scalar_write(index, replacement)
  array = self
  if __p_array_frozen(array)
    __p_fail_frozen
  end
  length = __p_array_len(array)
  index = __p_index_integer(index)
  if __p_index_lt(index, 0)
    index = __p_index_add(index, length)
  end
  if __p_index_lt(index, 0)
    __p_fail_index
  end
  unless __p_index_lt(index, __p_array_limit)
    __p_fail_capacity
  end
  target = __p_index_add(index, 1)
  if __p_index_lt(target, length)
    target = length
  end
  __p_array_reserve_exact(array, target)
  cursor = length
  while __p_index_lt(cursor, index)
    __p_array_write_cap(array, cursor, nil)
    cursor = __p_index_add(cursor, 1)
  end
  __p_array_write_cap(array, index, replacement)
  __p_array_commit_len(array, target)
  replacement
end
