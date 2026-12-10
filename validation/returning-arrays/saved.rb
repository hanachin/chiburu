class SavedArrays
  def initialize
    @items = [8]
    @other = [8]
    $items = @items
    captured = @items
    @read = -> { captured }
    @append = ->(n) { captured << n }
  end

  def call(env)
    start = @read.call[0].to_s
    @append.call(-31)
    after = $items[-1].to_s
    @other.push(99)
    @items.shift
    [200, {}, [start, '/', after, '/', @read.call[0].to_s, '/', @other[-1].to_s, '/', $items.length.to_s]]
  end
end
Chiburu.run(SavedArrays.new)
