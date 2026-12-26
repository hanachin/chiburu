class EdgeProbe
  def choose(other, flag)
    if other == 'set'
      return [10, 300] if flag
      return {number: 5, status: 201}
    end
    return {number: 7, status: 200} if flag
    [2, 302]
  end

  def call(env)
    # Compare an owned byte string before resuming at the mixed return.
    result = choose(env['HTTP_X_ALT'].to_s.b, env.key?('HTTP_X_SHIFT'))
    if result.is_a?(Array)
      number, status = result
    else
      number, status = result[:number], result[:status]
    end
    [200, {}, [(number + 1).to_s, ':', status.to_s]]
  end
end
Chiburu.run EdgeProbe.new
