class ExecReceiver
  def initialize; @value=7; end
  def run
    local=3
    result=instance_exec(2, extra:4) { |n, extra:, &block| [@value+n+extra+local, block] }
    raise 'lexical self restored' unless @value==7
    result
  end
end
raise 'exec arguments' unless ExecReceiver.new.run==[16,nil]
outer=self
obj=Object.new
raise 'self switch' unless obj.instance_exec { self }.equal?(obj)
raise 'outer self' unless self.equal?(outer)
raise 'primitive self' unless 4.instance_exec(3) { |x| self+x }==7
raise 'break result' unless obj.instance_exec { break 42 }==42
raise 'splat keywords' unless obj.instance_exec(*[1,2], **{a:3}) { |*args,**kw,&blk| [args,kw,blk] }==[[1,2],{a:3},nil]
raise 'tap identity' unless obj.tap { |v| raise 'yield self' unless v.equal?(obj) }.equal?(obj)
raise 'tap break' unless obj.tap { break 6 }==6
raise 'nil fresh arrays' if nil.to_a.equal?(nil.to_a)
raise 'nil fresh hashes' if nil.to_h.equal?(nil.to_h)
raise 'nil conversions' unless nil.to_i==0 && nil.to_f==0.0
raise 'reflection' unless nil.respond_to?(:to_h) && obj.respond_to?(:instance_exec)
begin
  obj.instance_exec
  raise 'missing block'
rescue ArgumentError
end
class OverrideExec
  def instance_exec; :custom; end
end
raise 'override' unless OverrideExec.new.instance_exec==:custom
puts 'CHIBURU_PROBE_PASS'
