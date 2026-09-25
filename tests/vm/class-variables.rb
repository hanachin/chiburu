def check(value)
  raise 'class variable regression' unless value
end
class Parent
  @@value = nil
  def self.value; @@value; end
  def value; @@value; end
  def value=(value); @@value=value; end
  class << self
    @@singleton = :shared
    def singleton; @@singleton; end
  end
end
class Child < Parent
  def change(value); @@value=value; end
end
class Sibling < Parent; end
check(Parent.value == nil)
Child.new.change(42)
check(Parent.value == 42)
check(Sibling.new.value == 42)
check(Child.singleton == :shared)
class Separate
  @@value = :separate
  def self.value; @@value; end
end
check(Separate.value == :separate)
module Shared
  @@m = 1
  def module_value; @@m; end
  class << self
    def value; @@m; end
  end
end
class Included
  @@m = 2
  include Shared
  def self.value; @@m; end
  def self.write(value); @@m=value; end
end
check(Included.value == 1)
Included.write(9)
check(Included.value == 1)
check(Shared.value == 1)
check(Included.new.module_value == 1)
class Missing
  def value; @@missing; end
end
raised=false
begin
  Missing.new.value
rescue NameError
  raised=true
end
check(raised)
@@top = 1
anonymous = Class.new { @@top = 2; def self.top; @@top; end }
check(@@top == 2)
check(anonymous.top == 2)
class FrozenParent
  @@frozen = nil
  def self.value; @@frozen; end
  freeze
end
class FrozenChild < FrozenParent
  def value=(value); @@frozen=value; end
end
raised=false
begin
  FrozenChild.new.value=1
rescue FrozenError
  raised=true
end
check(raised)
check(FrozenParent.value == nil)
check(FrozenParent.frozen?)
module FrozenModule
  freeze
  begin
    @@fresh = 1
  rescue FrozenError
    $frozen_module_error = true
  end
end
check($frozen_module_error)
puts 'CHIBURU_PROBE_PASS'
