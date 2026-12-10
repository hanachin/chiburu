class StaticCoreCollections
  SAVED = {items: [1, 'yes']}.freeze

  def call(env)
    value = env['PATH_INFO'].to_s
    first = [1, [value, {ok: 3}]]
    second = [1, ['yes', {ok: 3}]]
    array = [value, 'no', 'yes']
    prefix = array.first(2)
    suffix = array.last(2)
    reverse = array.reverse
    array.reverse!
    removed = array.delete_at(-1)
    missed = array.delete_at(-9)
    array.concat(prefix)
    array.concat(array)
    frozen_result = begin
      [1, 2].freeze.reverse!
      false
    rescue FrozenError
      true
    end
    negative = begin
      array.first(-1)
      false
    rescue ArgumentError
      true
    end
    a = []
    a << a
    b = []
    b << b
    pieces = value.split(',')
    results = [
      (pieces == ['yes', 'no']).to_s,
      (pieces != ['yes']).to_s,
      pieces.eql?(['yes']).to_s,
      (first == second).to_s,
      first.eql?(second).to_s,
      (first != second).to_s,
      ({items: [1, value], tag: 2} == {tag: 2, items: [1, 'yes']}).to_s,
      ({items: [1, value]}.eql?(SAVED)).to_s,
      ([value].index('yes') || -1).to_s,
      (['yes', value, 'yes'].rindex(value) || -1).to_s,
      (a == a).to_s,
      (a == b).to_s,
      (a.eql?(b)).to_s,
      ([1] == [1.0]).to_s,
      ([1].eql?([1.0])).to_s,
      removed,
      missed.nil?.to_s,
      prefix.join(','), suffix.join(','), reverse.join(','), array.join(','),
      frozen_result.to_s, negative.to_s
    ]
    [200, {}, [results.join('|')]]
  end
end

Chiburu.run(StaticCoreCollections.new)
