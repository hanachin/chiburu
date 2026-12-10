class SelectorTarget
  def method_missing(name, *args)
    Host::Stdio.write('method_missing')
    'handled'
  end

  def with_argument(value)
    yield(value)
  end
end

class BadSelector
  def inspect
    Host::Stdio.write('inspect')
    'custom selector'
  end
end

class RaisingSelector
  def inspect
    Host::Stdio.write('inspect')
    raise ArgumentError, 'inspect failed'
  end
end

class VisibilityTarget
  private
  def secret
    'private method'
  end
end

class SelectorApp
  def call(env)
    Host::Stdio.write('before')
    begin
      value = case env['PATH_INFO']
      when '/send' then 'abc'.send(nil)
      when '/__send__' then 'abc'.__send__(nil)
      when '/integer' then 'abc'.public_send(7)
      when '/false' then 'abc'.public_send(false)
      when '/inspect' then 'abc'.public_send(BadSelector.new)
      when '/inspect-raises' then 'abc'.send(RaisingSelector.new)
      when '/private' then VisibilityTarget.new.send(:secret)
      when '/public-private' then VisibilityTarget.new.public_send(:secret)
      when '/no-name' then 'abc'.public_send
      when '/unknown' then 'abc'.public_send('unknown_selector')
      when '/symbol' then 'abc'.public_send(:reverse)
      when '/string' then 'abc'.public_send('upcase')
      when '/missing-handler' then SelectorTarget.new.public_send('unknown_selector')
      when '/invalid-handler' then SelectorTarget.new.public_send(nil)
      when '/block' then SelectorTarget.new.public_send(:with_argument, 'arg') { |v| v + '!' }
      else 'abc'.public_send(nil)
      end
    rescue TypeError => error
      Host::Stdio.write('rescued TypeError')
      value = error.message
    rescue ArgumentError
      Host::Stdio.write('rescued ArgumentError')
      value = 'ArgumentError'
    rescue NoMethodError
      Host::Stdio.write('rescued NoMethodError')
      value = 'NoMethodError'
    ensure
      Host::Stdio.write('ensure')
    end
    [200, {'content-type' => 'text/plain'}, [value]]
  end
end

Chiburu.run(SelectorApp.new)
