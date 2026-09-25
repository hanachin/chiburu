raise 'utf8 length' unless :"aあ\0b".length == 4
raise 'utf8 size' unless :"こんにちは世界!".size == 8
raise 'empty' unless :"".empty?
raise 'nonempty' if :a.empty?
original = :hEllO
raise 'uppercase' unless original.upcase == :HELLO
raise 'lowercase' unless original.downcase == :hello
raise 'capitalize' unless original.capitalize == :Hello
raise 'source changed' unless original == :hEllO
raise 'casecmp boolean' unless :HELLO.casecmp?(:hello)
raise 'casecmp mismatch' if :HELLO.casecmp?(:world)
raise 'casecmp type' unless :hello.casecmp?("hello").nil?
name = "symbol_dynamic_" + "created"
symbol = name.to_sym
symbols = Symbol.all_symbols
raise 'dynamic absent' unless symbols.include?(symbol)
raise 'duplicate symbol' unless symbols.count(symbol) == 1
raise 'converted absent' unless Symbol.all_symbols.include?(original.capitalize)
begin
  :x.length(1)
  raise 'length arity'
rescue ArgumentError
end
begin
  :x.casecmp
  raise 'casecmp arity'
rescue ArgumentError
end
class Symbol
  def length
    99
  end
end
raise 'length override' unless :abc.length == 99
class << Symbol
  def all_symbols
    [:custom]
  end
end
raise 'all_symbols override' unless Symbol.all_symbols == [:custom]
puts 'CHIBURU_PROBE_PASS' 
