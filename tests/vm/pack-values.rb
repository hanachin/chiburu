def verify_pack(value)
  raise 'pack mismatch' unless value
end
verify_pack([0,255,256,-1].pack('C*').bytes == [0,255,0,255])
verify_pack([-1,-128].pack('c2').unpack('c*') == [-1,-128])
verify_pack([1,2].pack('n2').bytes == [0,1,0,2])
verify_pack([0x1234].pack('S>').bytes == [0x12,0x34])
verify_pack([1,2].pack('V2').unpack('N2') == [16777216,33554432])
verify_pack([3.5,-2.0].pack('e g').unpack('e g') == [3.5,-2.0])
verify_pack([1.25].pack('G').unpack1('G') == 1.25)
verify_pack(['abc'].pack('a5') == "abc\0\0")
verify_pack(['abc'].pack('A5') == 'abc  ')
verify_pack(['abc'].pack('Z').bytes == [97])
verify_pack(['abc'].pack('Z*').unpack('Z*') == ['abc'])
verify_pack(['100'].pack('b3').unpack('b3') == ['100'])
verify_pack(['f01'].pack('H3').unpack('H3') == ['f01'])
verify_pack([0,128,16384].pack('w*').unpack('w*') == [0,128,16384])
verify_pack([0,0x7f,0x80,0x800,0x1f600].pack('U*').unpack('U*') == [0,0x7f,0x80,0x800,0x1f600])
verify_pack(''.unpack('C2') == [])
verify_pack("\x01".unpack('S C') == [nil,1])
verify_pack("\x80".unpack('w') == [0])
verify_pack(''.unpack1('C') == nil)
verify_pack([1,2].pack("C # comment\n C").bytes == [1,2])
verify_pack([1,2].pack('C x2 C').bytes == [1,0,0,2])
verify_pack([1,2].pack('C @3 C').bytes == [1,0,0,2])
verify_pack([].pack('C') == '')
begin
  ['x'].pack('C')
  raise 'numeric type'
rescue TypeError
end
begin
  [-1].pack('U')
  raise 'unicode range'
rescue RangeError
end
begin
  "\xc0\x80".unpack('U')
  raise 'overlong utf8'
rescue ArgumentError
end
# Codec round trips across line boundaries, padding and binary bytes.
codec_data = "\0\1\xffHello, World!\n" * 4
['m','m0','m3','u','u2','M','M4'].each do |format|
  verify_pack([codec_data].pack(format).unpack1(format) == codec_data)
end
verify_pack(['A','B'].pack('m0 m0').unpack('m m') == ['A','B'])
verify_pack(["a \nb\tc"].pack('M').unpack1('M') == "a \nb\tc")
verify_pack([''].pack('u') == '')
verify_pack(''.unpack1('m') == '')
puts 'CHIBURU_PROBE_PASS'
