class ClassArrayRoute
  def self.prepare
    @items = [8]
    @other = [8]
    $items = @items
    captured = @items
    @read = -> { captured }
    @append = ->(n) { captured << n }
  end

  def self.items
    @items
  end

  def self.call(env)
    start = @read.call[0].to_s
    @append.call(-31)
    after = $items[-1].to_s
    @other.push(99)
    items.shift
    marker = (env['PATH_INFO'] + '!').public_send(env['HTTP_X_METHOD'])
    [200, {}, [start, '/', after, '/', @read.call[0].to_s, '/', @other[-1].to_s, '/', $items.length.to_s, '/', marker]]
  end
end

class InheritedArrayRoute < ClassArrayRoute
end

InheritedArrayRoute.prepare
Chiburu.run(InheritedArrayRoute)
