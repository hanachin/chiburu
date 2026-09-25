top_class=Class.new
top_class.class_exec { def top_private; 1; end }
begin
  top_class.new.top_private
  raise 'top level visibility'
rescue NoMethodError
end
def run_class_extension_checks; yield; end
run_class_extension_checks do
parent=Class.new
child=Class.new(parent)
grandchild=Class.new(child)
raise 'direct subclasses' unless parent.subclasses==[child] && child.subclasses==[grandchild]
raise 'ancestry' unless child<parent && parent>child && parent<=parent && !(parent<parent)
raise 'unrelated' unless Class.new.<(parent).nil?
raise 'builtin ancestry' unless Integer<Numeric && Class<Module && child<Object
begin
  child < 3
  raise 'comparison type'
rescue TypeError
end
obj=child.new
sc=class << obj; self; end
raise 'object attachment' unless sc.singleton_class? && sc.attached_object.equal?(obj)
cs=class << child; self; end
raise 'class attachment' unless cs.attached_object.equal?(child)
raise 'reflection' unless child.respond_to?(:subclasses)
raise 'normal class' if child.singleton_class?
mod=Module.new
mod.module_exec(2, plus:3) do |a,plus:|
  const_set :VALUE,a+plus
  def public_method; 17; end
end
raise 'exec result' unless mod::VALUE==5
child.class_exec(mod) { |m| include m }
raise 'defined method' unless child.new.public_method==17
raise 'break' unless child.class_exec { break 9 }==9
child.class_exec { private; def hidden; 1; end }
child.class_exec { def visible; 2; end }
begin
  child.new.visible
  raise 'visibility context lost'
rescue NoMethodError
end
child.__send__(:public,:visible)
raise 'explicit public' unless child.new.visible==2
begin
  child.class_exec
  raise 'missing block'
rescue ArgumentError
end
puts 'CHIBURU_PROBE_PASS'

end
