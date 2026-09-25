# Keep internal IREP indices 218..222 stable.
def __object_tap
  yield self
  self
end

def __nil_to_a
  []
end

def __nil_to_h
  {}
end

def __nil_to_i
  0
end

def __nil_to_f
  0.to_f
end
