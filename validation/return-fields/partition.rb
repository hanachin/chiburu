class PartitionProbe
  def choose(other, flag)
    if other
      return [10, 300] if flag
      return {number: 5, status: 201}
    end
    return {number: 7, status: 200} if flag
    return [2, 302]
  end
  def call(env)
    result = choose(env['HTTP_X_ALT'], env['HTTP_X_SHIFT'])
    if result.is_a?(Array)
      number, status = result
    else
      number = result[:number]
      status = result[:status]
    end
    [200, {}, [(number + 1).to_s, ':', status.to_s]]
  end
end
Chiburu.run PartitionProbe.new
