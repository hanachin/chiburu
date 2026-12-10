class AliasProbe
  def initialize
    @items = []
    captured = @items
    @append = ->(value) { captured << value; 0 }
    @captured = -> { captured }
  end

  def exercise(value)
    @append.call(value)
    [@items, @captured.call]
  end

  def call(env)
    pair = exercise(env['VALUE'].to_i)
    [200, {'content-type' => 'text/plain'}, [pair[0].join(',') + '/' + pair[1].join(',')]]
  end
end
Chiburu.run(AliasProbe.new)
