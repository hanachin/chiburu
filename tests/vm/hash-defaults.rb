def check(value)
  raise 'hash default mismatch' unless value
end
h=Hash.new(7)
check(h[:absent]==7)
check(h.default==7)
check(h.default(:x)==7)
check(h.default_proc.nil?)
h[:present]=nil
check(h[:present].nil?)
check(h.key?(:present))
check(!h.key?(:absent))
check(h.fetch(:present).nil?)
check(h.fetch(:absent,9)==9)
caught=false
begin
  h.fetch(:absent)
rescue TypeError
  raise 'wrong KeyError hierarchy'
rescue IndexError => e
  check(e.class==KeyError)
  caught=true
end
check(caught)
h.default=11
check(h[:absent]==11)
b=h.dup
check(b.default==11)
b[:present]=4
check(h[:present].nil?)
check(b[:present]==4)
h.clear
check(h[:present]==11)
check(h.empty?)
puts 'CHIBURU_PROBE_PASS'
