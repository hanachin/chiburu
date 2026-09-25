$encoding_check = 0
def check(value)
  $encoding_check += 1
  raise "encoding regression #{$encoding_check}" unless value
end
def raises(klass)
  begin
    yield
  rescue klass
    return
  end
  raise 'expected exception'
end
check(Encoding.class == Module)
check(Encoding::UTF_8 == 'UTF-8' && Encoding::UTF_8.frozen?)
check(Encoding::BINARY.equal?(Encoding::ASCII_8BIT))
check(Encoding::BINARY.frozen?)
s = 'あ'
alias_s = s
check(s.length == 1 && s.bytesize == 3)
check(s.force_encoding('bInArY').equal?(s))
check(alias_s.encoding == Encoding::BINARY && alias_s.length == 1)
check(s.valid_encoding?)
check(s.force_encoding('uTf-8').equal?(s) && s.length == 1)
b = s.b
check(!s.equal?(b) && s.encoding == Encoding::UTF_8)
check(b.encoding == Encoding::BINARY && b.length == 1)
# mruby 4.0 resets the binary flag on newly copied strings.
check(b.dup.encoding == Encoding::UTF_8 && b.clone.encoding == Encoding::UTF_8)
check(b[0].encoding == Encoding::UTF_8 && b[0].bytes == [227])
check(b.chars.map { |c| c.bytes } == [[227], [129], [130]])
check(b.ord == 227 && b.reverse.bytes == [227, 129, 130])
check((b + '').encoding == Encoding::UTF_8)
b << 'x'
check(b.encoding == Encoding::BINARY && b.length == 2)
b.clear
check(b.encoding == Encoding::BINARY && b.empty?)
f = 'あ'.freeze
check(f.force_encoding('BINARY').equal?(f) && f.encoding == Encoding::BINARY)
check(!"\xfe".valid_encoding? && "\xfe".b.valid_encoding?)
check(!"\xe3\x81".valid_encoding? && "\xe3\x81\x82".valid_encoding?)
check(171.chr('UTF-8') == '«' && 171.chr('ASCII-8BIT').bytes == [171])
raises(TypeError) { s.force_encoding(:BINARY) }
raises(ArgumentError) { s.force_encoding('ASCII') }
raises(ArgumentError) { s.encoding(1) }
raises(ArgumentError) { s.valid_encoding?(1) }
raises(ArgumentError) { s.force_encoding }
puts 'CHIBURU_PROBE_PASS'
