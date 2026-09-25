def check(value)
  raise 'native method mismatch' unless value
end
def expect(klass)
  begin
    yield
  rescue Exception => e
    raise unless e.kind_of?(klass)
    return
  end
  raise 'exception missing'
end
Integer.alias_method :saved_to_s, :to_s
check(12.saved_to_s == '12')
check(12.respond_to?(:saved_to_s))
Integer.remove_method :to_s
check(12.to_s == '#<Integer>')
check(12.saved_to_s == '12')
Integer.alias_method :to_s, :saved_to_s
Integer.remove_method :saved_to_s
check(12.to_s == '12')
expect(NoMethodError) { 12.saved_to_s }
expect(NameError) { Integer.remove_method :saved_to_s }
expect(NameError) { Integer.alias_method :bad, :missing }
Integer.alias_method :saved_chr, :chr
Integer.undef_method :chr
expect(NoMethodError) { 65.chr }
check(!65.respond_to?(:chr))
check(!Integer.instance_methods.include?(:chr))
check(Integer.instance_methods(false).include?(:saved_chr))
check(65.saved_chr == 'A')
Integer.alias_method :chr, :saved_chr
Integer.remove_method :saved_chr
check(65.chr == 'A')
puts 'CHIBURU_PROBE_PASS'
