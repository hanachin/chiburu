def check(value)
  raise 'hash freeze mismatch' unless value
end
def frozen_error
  caught=false
  begin
    yield
  rescue FrozenError
    caught=true
  end
  check(caught)
end
h=Hash.new(2)
h[:a]=1
check(h.freeze.equal?(h))
check(h.frozen?)
frozen_error{h[:a]=3}
frozen_error{h.store(:b,2)}
frozen_error{h.default=4}
frozen_error{h.delete(:a)}
frozen_error{h.clear}
frozen_error{h.merge!({b:2})}
check(h[:a]==1)
check(h[:x]==2)
b=h.dup
check(!b.frozen?)
check(b.default==2)
b[:a]=3
check(h[:a]==1)
puts 'CHIBURU_PROBE_PASS'
