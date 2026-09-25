def check(value)
  raise 'conversion mismatch' unless value
end
check("Äéßabc\xff".upcase=="ÄéßABC\xff")
check("ÄÉABC\xff".downcase=="ÄÉabc\xff")
s="ÄÉ\xff"
check(s.upcase!.nil?)
check('1_2.3_4tail'.to_f==12.34)
check('1_2.3__4'.to_f==12.3)
check('68._7'.to_f==68.0)
check('  -.9e+2tail'.to_f==-90.0)
check('1e+'.to_f==1.0)
check('_2'.to_f==0.0)
check("4\xff".to_f==4.0)
check("\0".inspect=='"\\x00"')
check("猫\xff".inspect=='"猫\\xff"')
check('a"b'.inspect=='"a\\"b"')
check('#{x}'.inspect=='"\\#{x}"')
puts 'CHIBURU_PROBE_PASS'
