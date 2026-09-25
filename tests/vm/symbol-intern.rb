def check(value)
  raise 'symbol intern regression' unless value
end
n = 3
check(:"abc#{n}def" == :abc3def)
check(%I[abc#{n}def #{n+1} 日本#{n}] == [:abc3def, :'4', :'日本3'])
check(:"#{nil}" == :'')
check(:"#{true}" == :true)
text = 'dynamic-' + 'symbol'
first = text.to_sym
check(:"#{text}".equal?(first))
check(first.to_s == 'dynamic-symbol')
text.setbyte(0, 88)
check(first.to_s == 'dynamic-symbol')
check(:"#{text}".to_s == 'Xynamic-symbol')
check(:"a\0#{n}".to_s == "a\0#{n}")
i=0
while i<40
  check(:"repeat-#{n}".equal?('repeat-3'.to_sym))
  i+=1
end
puts 'CHIBURU_PROBE_PASS'
