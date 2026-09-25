def check(value)
  raise 'integer split regression' unless value
end

check(7 % 3 == 1)
check((-7) % 3 == 2)
check([1, 2, 3].rotate(4) == [2, 3, 1])
check((6 & 3) == 2 && (6 | 3) == 7 && (6 ^ 3) == 5 && ~0 == -1)
check((3 << 2) == 12 && (12 >> 2) == 3)
check((8 << -2) == 2 && (2 >> -2) == 8)
check(5[0] == 1 && 5[1] == 0 && 5[-1] == 0)
check((-5)[0] == 1 && (-5)[2] == 0 && (-5)[100] == 1)
def neg(x) = -x
def pos(x) = +x
check(neg(5) == -5 && pos(5) == 5)
check(neg(1.5) == -1.5 && pos(1.5) == 1.5)
check((true & nil) == false && (true | nil) == true && (true ^ true) == false)
puts 'CHIBURU_PROBE_PASS'
