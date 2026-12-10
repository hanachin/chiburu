class StaticArrayTransforms
  def call(env)
    input = env['PATH_INFO'].to_s
    list = input.split(',')
    alias_to_list = list
    before = list.first.to_s
    reversed = list.reverse
    dynamic_rotation = list.rotate(input.bytesize).first.to_s
    large_rotation = list.rotate(-2147483647).first.to_s
    list.rotate!(-2)
    rotated_first = alias_to_list.first.to_s
    alias_to_list.reverse!
    reversed_in_place = list.first.to_s
    removed = list.shift(1)
    list.unshift('front')
    finite = [nil, false, 0, input]
    finite_count = finite.compact.length
    finite.rotate!(-1)
    finite_first = finite.shift.to_s
    finite.unshift(input, 'x')
    finite_shift = finite.shift(2)
    negative_empty_shift = [].shift(-1).length
    negative_shift = begin
      [1].shift(-1)
      '-'
    rescue ArgumentError => error
      error.message
    end
    frozen_rotate = begin
      [].freeze.rotate!(0)
      false
    rescue FrozenError
      true
    end
    cells = [
      before, reversed.first.to_s, dynamic_rotation, large_rotation, rotated_first,
      reversed_in_place, removed.first.to_s, alias_to_list.first.to_s,
      finite_count.to_s, finite_first, finite_shift.last.to_s,
      negative_empty_shift.to_s, negative_shift, frozen_rotate.to_s
    ]
    [200, {}, [cells.join('|')]]
  end
end
Chiburu.run StaticArrayTransforms.new
