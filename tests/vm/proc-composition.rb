def verify_proc_composition(value)
  raise 'proc extension mismatch' unless value
end
add = proc { |x,y| x+y }
c = add.curry
left = c[10]
right = c[20]
verify_proc_composition(left[1] == 11)
verify_proc_composition(right[2] == 22)
verify_proc_composition(c[3,4] == 7)
verify_proc_composition(!c.lambda?)
strict = ->(x,y=3) { x+y }
verify_proc_composition(strict.curry[2] == 5)
verify_proc_composition(strict.curry(2)[2][4] == 6)
verify_proc_composition(strict.curry.lambda?)
begin
  strict.curry(0)
  raise 'curry arity'
rescue ArgumentError
end
variadic = ->(x,*rest) { [x,rest] }
verify_proc_composition(variadic.curry(3)[1][2,3] == [1,[2,3]])
verify_proc_composition(proc { 42 }.curry.call == 42)
first = ->(x, factor:, **options, &block) { block.call(x*factor+options[:offset]) }
last = ->(n) { n+1 }
verify_proc_composition((last << first).call(3,factor:2,offset:4) { |x| x*2 } == 21)
verify_proc_composition((first >> last).call(3,factor:2,offset:4) { |x| x*2 } == 21)
class ProcCallable
  def call(x)
    x*3
  end
end
verify_proc_composition((last << ProcCallable.new).call(2) == 7)
verify_proc_composition((last >> ProcCallable.new).call(2) == 9)
verify_proc_composition((last << first).lambda?)
verify_proc_composition(last.respond_to?(:curry))
verify_proc_composition(last.respond_to?(:parameters))
# These Procs come from internal Ruby, whose LVAR rows move during packing.
verify_proc_composition(c.parameters == [[:rest, :args]])
verify_proc_composition((last << first).parameters == [[:rest, :args], [:keyrest, :opts], [:block, :block]])
verify_proc_composition((first >> last).parameters == [[:rest, :args], [:keyrest, :opts], [:block, :block]])
p = ->(unique_parameter_name) {}
verify_proc_composition(p.parameters[0][1].to_s == 'unique_parameter_name')
verify_proc_composition(p.parameters[0][0].to_s == 'req')
verify_proc_composition(proc { |x| }.parameters[0][0].to_s == 'opt')
verify_proc_composition(->(*rest) {}.parameters[0][0].to_s == 'rest')
# mruby 4.0.0 reports the named block in the first keyword slot here.
verify_proc_composition(->(x:,y:2,**options,&handler) {}.parameters == [[:key,:handler],[:key,:x],[:keyrest,:options],[:block,:handler]])
verify_proc_composition(p.inspect.include?('(lambda)'))
puts 'CHIBURU_PROBE_PASS'
