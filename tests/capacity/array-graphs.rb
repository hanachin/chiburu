def check(value)
  raise 'array graph mismatch' unless value
end
# Identities 0 and 64 must not alias in path marks; 1 and 65 must not
# alias when comparing one shared Array against two distinct Arrays.
root = []
first = [1]
62.times { unused = [] }
child = [1]
other = [2]
root << child
check(root.hash == [first].hash)
left = [child, child]
right = [first, other]
check(!(left == right))
check((left <=> right) == -1)
a = [1, [2]]
b = [1, [2]]
check(a == b)
check(a.eql?(b))
check((a <=> b) == 0)
check(a.hash == b.hash)
check(a.flatten == [1, 2])
x = []
x << x
y = []
y << y
check(x == x)
check(x.hash == x.hash)
bad = [1, [3]]
check(!(a == bad))
check(!a.eql?(bad))
check((a <=> bad) == -1)
puts 'CHIBURU_PROBE_PASS'
