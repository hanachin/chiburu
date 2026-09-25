class DefinitionHooks
  @events = []
  def self.events; @events; end
  def self.method_added(name)
    @events << name
    define_method(:nested) { 7 } if name == :first
    :ignored
  end
  def first; 1; end
end
raise unless DefinitionHooks.events == [:first, :nested]
raise unless DefinitionHooks.define_method(:second) { 2 } == :second
raise unless DefinitionHooks.events == [:first, :nested, :second]
raise unless DefinitionHooks.new.nested == 7
o = Object.new
def o.events; @events; end
def o.singleton_method_added(name)
  @events ||= []
  @events << name
  :ignored
end
def o.one; 1; end
class << o
  def two; 2; end
end
raise unless o.define_singleton_method(:three) { 3 } == :three
raise unless o.events == [:singleton_method_added, :one, :two, :three]
class RaisingHook
  def self.method_added(name)
    raise ArgumentError
  end
end
begin
  RaisingHook.define_method(:kept) { 8 }
  raise 'missing hook error'
rescue ArgumentError
end
raise unless RaisingHook.new.kept == 8
puts 'CHIBURU_PROBE_PASS'
