def check(value)
  raise 'method visibility split regression' unless value
end

def expect_no_method
  begin
    yield
  rescue NoMethodError
    return
  end
  raise 'expected NoMethodError'
end

class VisibilityParent
  def inherited_value
    :parent
  end
end

class VisibilitySplit < VisibilityParent
  private
  def hidden
    :hidden
  end

  protected
  def guarded
    :guarded
  end

  public
  def visible
    :visible
  end

  def call_guarded(other)
    other.guarded
  end

  def removed
    :removed
  end
  remove_method :removed
  undef_method :inherited_value
end

object = VisibilitySplit.new
check(object.visible == :visible)
expect_no_method { object.hidden }
check(object.call_guarded(VisibilitySplit.new) == :guarded)
expect_no_method { object.removed }
expect_no_method { object.inherited_value }

module VisibilityFunctions
  def twice(value)
    value * 2
  end
  module_function :twice
end
check(VisibilityFunctions.twice(3) == 6)

puts 'CHIBURU_PROBE_PASS'
