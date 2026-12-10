class UnusedMethods
  alias_method :unused_raise, :raise
  define_method(:unused) { raise 'unreachable' }
end

class RouteMethods
  def self.define_reader(name, items)
    install_reader = -> { define_singleton_method(name, -> { items }) }
    install_reader.call
  end

  def self.install
    @items = [8]
    @other = [8]
    captured = @items
    $items = captured
    define_reader(:items, captured)
    define_reader(:other_items, @other)
    singleton_class.alias_method(:read_items, :items)
    define_singleton_method(:append_item, ->(n) { captured << n })
  end

  def self.entry_body
    ->(env) {
      start = read_items[0].to_s
      append_item(-31)
      after = $items[-1].to_s
      @other.push(99)
      @items.shift
      marker = (env['PATH_INFO'] + '!').public_send(env['HTTP_X_METHOD'])
      [200, {}, [start, '/', after, '/', read_items[0].to_s, '/', other_items[-1].to_s, '/', $items.length.to_s, '/', marker]]
    }
  end

  define_singleton_method(:call, entry_body)
end

class StoredRoute < RouteMethods
end

StoredRoute.install
Chiburu.run(StoredRoute)
