def check(value)
  raise 'hash block mismatch' unless value
end
h = Hash.new { |map, key| map[key] = key + 3 }
check(h.default.nil?)
check(h.default_proc.class == Proc)
check(h[2] == 5)
check(h[2] == 5)
check(h.size == 1)
h[:nil] = nil
check(h.fetch(:nil) { raise 'unexpected fallback' }.nil?)
check(h.fetch(:missing, 9) { |key| key } == :missing)
check(h.delete(:nil) { raise 'unexpected fallback' }.nil?)
check(h.delete(:missing) { |key| key } == :missing)
copy = h.dup
check(copy[4] == 7)
check(!h.key?(4))
h.default = 11
check(h.default_proc.nil?)
check(h[9] == 11)
check(copy[0] == 3)
check(copy[0] == 3)
check(!h.key?(0))
puts 'CHIBURU_PROBE_PASS'
