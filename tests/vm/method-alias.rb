def check(value)
  raise 'alias mismatch' unless value
end
class AliasTarget
  def value
    7
  end
  alias_method :before, :value
  def value
    8
  end
end
check(AliasTarget.new.before==7)
check(AliasTarget.new.value==8)
class FactoryTarget
  self.class.alias_method :make, :new
end
check(FactoryTarget.make.class==FactoryTarget)
puts 'CHIBURU_PROBE_PASS'
