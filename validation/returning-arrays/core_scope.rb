class Time
  def self.parse(text)
    'captured/' + text
  end

  def self.iso8601(text)
    parse(text)
  end

  class << self
    alias_method :xmlschema, :iso8601
  end
end

class String
  def count(*)
    123
  end
end

class CoreScopeRoute
  def self.prepare
    @items = [8]
    @other = [8]
    $scope_items = @items
  end

  def self.call(env)
    before = @items[0].to_s
    @items.push(-31)
    after = $scope_items[-1].to_s
    @other.push(99)
    @items.shift
    label = Time.xmlschema(env['PATH_INFO'])
    [200, {}, [before, '/', after, '/', @items[0].to_s, '/', @other[-1].to_s, '/', $scope_items.size.to_s, '/', label]]
  end
end

CoreScopeRoute.prepare
Chiburu.run(CoreScopeRoute)
