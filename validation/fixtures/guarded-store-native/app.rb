class StoreBoundary
  class Holder
    attr_reader :stored
    def initialize(env)
      @env = env
      @stored = nil
    end

    def accept(value)
      @stored = if NilClass === value
        @env['PATH_INFO']
      elsif Integer === value
        [value]
      else
        value
      end
    end
  end

  def call(env)
    h = Holder.new(env)
    input = env['PATH_INFO'].to_s
    out = h.accept(input)
    distinct = input.dup
    first = out.equal?(input)
    second = h.stored.equal?(out)
    other = h.accept(distinct)
    third = other.equal?(distinct) && h.stored.equal?(distinct)
    [200, {}, [first && second && third ? 'aliases:' : 'lost:', out, other]]
  end
end
Chiburu.run StoreBoundary.new
