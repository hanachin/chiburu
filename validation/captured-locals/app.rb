class CaptureProbe
  def once(x, i)
    increment = -> { x += 1; 0 }
    increment.call
    i += 7
    [x, i]
  end

  def advance(x, i)
    increment = -> { x += 1; 0 }
    sibling = -> { x += 2; 0 }
    increment.call
    i += 7
    x += 3
    sibling.call
    increment.call
    [x, i]
  end

  def exchange(spare, left, right)
    add = -> { left += right; 0 }
    change = -> { right -= 3; 0 }
    add.call
    change.call
    add.call
    [left, right, spare]
  end

  def local(x, i)
    x += 2
    i -= 1
    [x, i]
  end

  def call(env)
    a = env['A'].to_i
    b = env['B'].to_i
    c = env['C'].to_i
    result = case env['PATH_INFO']
    when '/local' then local(a, b)
    when '/once' then once(a, b)
    when '/exchange' then exchange(a, b, c)
    else advance(a, b)
    end
    [200, {'content-type'=>'text/plain'}, [result.join(',')]]
  end
end
Chiburu.run(CaptureProbe.new)
