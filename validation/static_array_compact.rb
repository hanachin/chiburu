class StaticArrayCompact
  def call(env)
    list = env['PATH_INFO'].to_s.split(',')
    # Short lists gain nil gaps because the write can extend the array.
    list[3] = 'tail'
    copy = list.compact
    compacted = list.compact!
    if compacted.nil?
      through_alias = '-'
    else
      list.rotate!(1)
      through_alias = compacted.first.to_s
    end
    unchanged = list.compact!.nil?
    frozen = begin
      [false].freeze.compact!
      false
    rescue FrozenError
      true
    end
    [200, {}, [[copy.length.to_s, through_alias, unchanged.to_s, frozen.to_s].join('|')]]
  end
end
Chiburu.run StaticArrayCompact.new
