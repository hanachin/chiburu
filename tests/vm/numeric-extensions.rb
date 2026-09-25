raise 'floor signed' unless (-7).div(3)==-3 && 7.div(-3)==-3
raise 'ceil signed' unless (-7).ceildiv(3)==-2 && 7.ceildiv(-3)==-2
raise 'float ceil' unless 3.ceildiv(1.2)==3
raise 'zero receiver' unless 0.nonzero?.nil? && (-4).nonzero? == -4
raise 'float zero receiver' unless 0.0.zero? && !1.0.zero? && 0.0.nonzero?.nil? && 1.5.nonzero? == 1.5
raise 'signed gcd/lcm' unless (-24).gcd(18)==6 && (-24).lcm(18)==72
raise 'modular power' unless 9.pow(1024,1000)==361 && (-2).pow(7,13)==-11
raise 'sqrt floor' unless Integer.sqrt(0)==0 && Integer.sqrt(15)==3 && Integer.sqrt(16)==4
raise 'signed bit length' unless (-1).bit_length==0 && (-5).bit_length==3
raise 'zero digits' unless 0.digits==[0] && 12345.digits(100)==[45,23,1]
puts 'CHIBURU_PROBE_PASS'
