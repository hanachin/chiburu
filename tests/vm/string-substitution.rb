def check(value)
  raise "substitution mismatch" unless value
end
x="aba"
check(x.gsub("a","c")=="cbc")
check(x.sub("a","c")=="cba")
check(x=="aba")
check(x.gsub("", ".")==".a.b.a.")
check("a".gsub(""){|s| s.length}=="0a0")
y=x.sub("なし","x")
check(y==x)
check(!y.equal?(x))
check(x.sub!("なし","x").nil?)
check(x.gsub!("a"){|s| "c"}.equal?(x))
check(x=="cbc")
check("abXcdXef".gsub("X", '<\\`>')=="ab<ab>cd<abXcd>ef")
check("abXcdXef".sub("X", '<\\\'>')=="ab<cdXef>cdXef")
check("a".sub("a", '<\\0><\\1>')=="<a><>")
check("abX".sub("X", '<\\\\>')=="ab<\\>")
check("a".sub("a"){ '\\0' }=='\\0')

check("same".hash=="same".dup.hash)
puts "CHIBURU_PROBE_PASS"
