def check(value)
  raise 'module lists split regression' unless value
end

module ModuleListsIncluded
end

module ModuleListsOuter
  CONST_A = 1
  module Nested
  end
end

class ModuleListsChild
  include ModuleListsIncluded
end

constants = ModuleListsOuter.constants(false)
check(constants.include?(:CONST_A))
check(constants.include?(:Nested))
check(ModuleListsChild.included_modules.include?(ModuleListsIncluded))

puts 'CHIBURU_PROBE_PASS'
