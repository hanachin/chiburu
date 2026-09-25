# Generic Enumerable#find/detect, including multi-value yields and early return.
def __enum_find(ifnone = nil)
  each do |*values|
    value = values.length <= 1 ? values[0] : values
    return value if yield(*values)
  end
  ifnone.call unless ifnone.nil?
end
