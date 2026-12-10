class ReturningArrays
  def append(values)
    values.push(37)
  end

  def call(env)
    a = [65539, -131073]
    b = a
    before = b[-1].to_s
    same = append(a)
    after = b[-1].to_s
    first = same.shift.to_s
    popped = a.pop.to_s
    size = b.size.to_s
    a.clear
    missing = b[0].to_s
    empty = a.pop.to_s
    outside = b[-110000].to_s
    b << env['PATH_INFO'].bytesize
    marker = (env['PATH_INFO'] + '!').public_send(env['HTTP_X_METHOD'])
    [200, {}, [before, '/', after, '/', first, '/', popped, '/', size, '/', missing, '/', a[0].to_s, '/', empty, '/', outside, '/', marker]]
  end
end
Chiburu.run(ReturningArrays.new)
