module TopIncludeA
  def greeting
    :a
  end
end
module TopIncludeB
  def greeting
    :b
  end
end
raise unless include(TopIncludeA, TopIncludeB).equal?(Object)
raise unless greeting == :a
raise unless Object.new.greeting == :a
raise unless include.equal?(Object)
begin
  include(1)
  raise 'missing type error'
rescue TypeError
end
class << Object
  def include(*mods)
    :overridden
  end
end
raise unless include(TopIncludeA) == :overridden
puts 'CHIBURU_PROBE_PASS'
