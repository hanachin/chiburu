raise unless Module.nesting == []
module LexicalOuter
  module Inner
    raise unless Module.nesting == [Inner, LexicalOuter]
    def self.scopes
      Module.nesting
    end
  end
end
module LexicalOuter::Inner
  raise unless Module.nesting == [LexicalOuter::Inner]
end
raise unless LexicalOuter::Inner.scopes == [LexicalOuter::Inner.singleton_class, LexicalOuter::Inner, LexicalOuter]
class LexicalSingleton
  class << self
    raise unless Module.nesting == [self, LexicalSingleton]
  end
end

def captured_locals(arg)
  outer = 1
  1.times do |index|
    inner = 2
    names = local_variables
    raise unless names.include?(:arg) && names.include?(:outer)
    raise unless names.include?(:index) && names.include?(:inner) && names.include?(:names)
    raise if names.include?(:captured_locals)
  end
  local_variables
end
raise unless captured_locals(0) == [:arg, :outer]
def bounded_locals
  variable = 1
  local_variables
end
unrelated = 2
raise unless bounded_locals == [:variable]
class LocalOverride
  def local_variables; [:custom]; end
end
raise unless LocalOverride.new.local_variables == [:custom]
puts 'CHIBURU_PROBE_PASS'
