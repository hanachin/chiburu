def check(value)
  raise 'micro Array mismatch' unless value
end
def expect_error(klass)
  begin
    yield
  rescue Exception => e
    check(e.class == klass)
    return
  end
  raise 'missing error'
end
a=[1,2,3]
replacement=[]
check(a.[]=(1,replacement).equal?(replacement))
check(a[1].equal?(replacement))
a[-1]=4
check(a==[1,replacement,4])
a[5]=8
check(a==[1,replacement,4,nil,nil,8])
a[1.9]=9
check(a[1]==9)
a.public_send(:[]=,0,6)
a.send(:[]=,*[1,7])
check(a[0]==6 && a[1]==7)
check(a.[]=(2,10){raise 'block must be ignored'}==10)
original=a.method(:[]=)
check(original.call(2,11)==11)
check(a[2]==11)
expect_error(IndexError){a[-100]=1}
expect_error(TypeError){a[nil]=1}
class NoIndexCoercion
  def to_int; raise 'must not call to_int'; end
end
expect_error(TypeError){a[NoIndexCoercion.new]=1}
f=[1].freeze
expect_error(FrozenError){f[0]=1}
# Same primitive spelling in ordinary Ruby must remain ordinary dispatch.
def __p_array_write_cap(a,i,x); :ordinary; end
check(__p_array_write_cap(a,0,99)==:ordinary)
check(a[0]==6)
expect_error(NoMethodError){a.public_send(:__p_array_commit_len,a,0)}
class MicroArray < Array
  def []=(i,x); 77; end
end
b=MicroArray.new
check(b.[]=(0,2)==77)
check(b.empty?)
class MicroWrapper
  def write(a,i,x); a.[]=(i,x); end
  alias copy_write write
end
check(MicroWrapper.new.copy_write(a,0,3)==3)
check(a[0]==3)
# Range/3-argument writes and Hash still use their existing algorithms.
c=[1,2,3];c[0..1]=[4];check(c==[4,3])
c[0,1]=[5,6];check(c==[5,6,3])
h={};h[:x]=4;check(h[:x]==4)
puts 'CHIBURU_PROBE_PASS'
