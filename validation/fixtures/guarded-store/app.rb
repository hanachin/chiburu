class GuardedStoreExample
  class Token
    def initialize(text)
      @text = text
    end

    def converted
      raise ArgumentError if @text == 'raise'
      @text
    end
  end

  class WritingToken < Token
    def initialize(holder)
      @holder = holder
    end

    def converted
      @holder.store(['changed-before-raise'])
      raise ArgumentError
    end
  end

  class Envelope
    attr_reader :item
    def initialize(item)
      @item = item
    end
  end

  class Holder
    attr_reader :slot
    def store(item)
      item = item.item while Envelope === item
      @slot = Token === item ? [item.converted] : item
    end
  end

  class Matcher
    def self.===(value)
      raise ArgumentError if value == 'raise'
      false
    end
  end

  def overridden(item)
    @slot = Matcher === item ? [item] : item
  end

  def call(env)
    path = env['PATH_INFO']
    h = Holder.new
    previous = ['initial']
    first = h.store(previous)
    if path == '/override'
      begin
        overridden('raise')
      rescue ArgumentError
        return [200, {}, ['override']]
      end
    elsif path == '/array'
      first << 'changed'
      return [200, {}, [previous.last, h.slot.last]]
    elsif path == '/side-effect'
      begin
        h.store(WritingToken.new(h))
      rescue ArgumentError
        return [200, {}, [h.slot.first]]
      end
    elsif path == '/frozen'
      h.freeze
      begin
        h.store(Token.new('ok'))
      rescue FrozenError
        return [200, {}, [h.slot.first]]
      end
    else
      begin
        token = Token.new(path == '/error' ? 'raise' : 'ok')
        wrapped = h.store(Envelope.new(token))
        second = h.store(token)
        wrapped << 'changed'
        return [200, {}, [wrapped.last, second.last, h.slot.last]]
      rescue ArgumentError
        return [200, {}, [h.slot.first]]
      end
    end
    [200, {}, ['unexpected']]
  end
end

Chiburu.run GuardedStoreExample.new
