class EffectProbe
  def choose(other, flag)
    Host::Stdio.write('begin')
    if other == 'set'
      Host::Stdio.write('alt')
      return [10, 300] if flag
      return {number: 5, status: 201}
    end
    Host::Stdio.write('normal')
    return {number: 7, status: 200} if flag
    [2, 302]
  end

  def call(env)
    result = choose(env['HTTP_X_ALT'], env['HTTP_X_SHIFT'])
    if result.is_a?(Array)
      number, status = result
    else
      number, status = result[:number], result[:status]
    end
    [200, {}, [(number + 1).to_s, ':', status.to_s]]
  end
end
Chiburu.run EffectProbe.new
