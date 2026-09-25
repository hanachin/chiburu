def check(value)
  raise 'module mixin split regression' unless value
end

$events = []
module IncludedSplit
  def self.included(base)
    $events << :included
  end
  def included_value
    11
  end
end

module PrependedSplit
  def self.prepended(base)
    $events << :prepended
  end
  def value
    :prepended
  end
end

class ModuleMixinsSplitClass
  include IncludedSplit
  prepend PrependedSplit
  def value
    :class
  end
end

check(ModuleMixinsSplitClass.include?(IncludedSplit))
check(ModuleMixinsSplitClass.new.included_value == 11)
check(ModuleMixinsSplitClass.new.value == :prepended)
check($events == [:included, :prepended])
puts 'CHIBURU_PROBE_PASS'
