def verify_proc_extension(value)
  raise 'proc extension mismatch' unless value
end
p = proc { |x, y| [x,y] }
verify_proc_extension(!p.lambda?)
verify_proc_extension(p.to_proc.equal?(p))
verify_proc_extension((p === 3) == [3,nil])
verify_proc_extension(p.yield(3,4) == [3,4])
l = lambda { |x| x+2 }
verify_proc_extension(l.lambda?)
verify_proc_extension(l.yield(5)==7)
begin
  l.yield(1,2)
  raise 'lambda arity'
rescue ArgumentError
end
begin
  proc { break }.call
  raise 'proc break'
rescue LocalJumpError
end
begin
  proc
  raise 'missing block'
rescue ArgumentError
end
class ProcExtensionOverride
  def proc
    :custom
  end
end
verify_proc_extension(ProcExtensionOverride.new.proc == :custom)
@proc_extension_marker = 7
verify_proc_extension(@proc_extension_marker == 7)
verify_proc_extension(p.inspect.include?('#<Proc:0x'))
verify_proc_extension(p.inspect.end_with?('>'))
puts 'CHIBURU_PROBE_PASS' 
