class MethodListsParent
  def inherited_public; :inherited_public; end
  protected
  def inherited_protected; :inherited_protected; end
  private
  def inherited_private; :inherited_private; end
end

class MethodListsChild < MethodListsParent
  def own_public; :own_public; end
  protected
  def own_protected; :own_protected; end
  private
  def own_private; :own_private; end
end

object = MethodListsChild.new
def object.singleton_only; :singleton_only; end

raise 'methods' unless object.methods
raise 'public_methods' unless object.public_methods
raise 'protected_methods' unless object.protected_methods
raise 'private_methods' unless object.private_methods
raise 'singleton_methods' unless object.singleton_methods
raise 'instance_methods' unless MethodListsChild.instance_methods(false)
raise 'public_instance_methods' unless MethodListsChild.public_instance_methods(false)
raise 'protected_instance_methods' unless MethodListsChild.protected_instance_methods(false)
raise 'private_instance_methods' unless MethodListsChild.private_instance_methods(false)

puts 'CHIBURU_PROBE_PASS'
