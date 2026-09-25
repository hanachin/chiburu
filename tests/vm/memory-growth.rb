def check(value)
  raise "assertion failed" unless value
end

s = "あ" * 24_000
check(s.bytesize == 72_000)
check(s.length == 24_000)
t = s + "z"
check(t.bytesize == 72_001)
check(t.reverse[0] == "z")
t[0] = "猫"
check(t[0] == "猫")
check(s[0] == "あ")
check(("a" * 70_000).upcase.bytesize == 70_000)
check(("a" * 70_000).dump.bytesize == 70_002)
check(("a" * 70_000).sub("a", "b").bytesize == 70_000)

a = Array.new(70_000, 7)
a[69_999] = 9
a << 10
check(a.length == 70_001)
check(a[69_999] == 9)
check(a[70_000] == 10)
check(a[65_530, 10].length == 10)

h = {}
i = 0
while i < 2_000
  h[i.to_s] = i
  i += 1
end
check(h.length == 2_000)
check(h["1999"] == 1_999)
check(h.keys.length == 2_000)

arrays = []
hashes = []
i = 0
while i < 100
  arrays << [i]
  hashes << {"value" => i}
  i += 1
end
check(arrays[99][0] == 99)
check(hashes[99]["value"] == 99)
puts "CHIBURU_PROBE_PASS"
