class MutableHashKey
  attr_accessor :code, :fail_hash
  def initialize(code)
    @code=code
  end
  def hash
    raise RuntimeError if @fail_hash
    @code
  end
  def eql?(other)
    other.kind_of?(MutableHashKey) && @code==other.code
  end
end

key=MutableHashKey.new(7)
h={}
# Use a populated table for the reference runtime's hashed lookup path.
17.times{|i|h[i]=i}
h[key]=:first
copy=h.dup
key.code=9
raise "cached key" unless h[key].nil? && copy[key].nil?
h.rehash
raise "rehash" unless h[key]==:first && copy[key].nil?
key.fail_hash=true
caught=false
begin
  h.rehash

rescue RuntimeError
  caught=true
end
raise "missing exception" unless caught
raise "atomic rehash" unless h.size==18 && h.values[-1]==:first
key.fail_hash=false

def h.default(key)
  self[key]=:created
end
raise "singleton default" unless h[:missing]==:created && copy[:missing].nil?

a={n:1}
b={n:1.0}
raise "equality mode" unless a==b && !a.eql?(b)
a[:cycle]=a
b[:cycle]=b
raise "cycle comparison" if a==b

source={a:1,b:2}
selected=source.select{|pair| pair[1]==2}
raise "selection" unless selected=={b:2} && source.size==2
raise "in-place" unless source.reject!{|pair| pair[0]==:a}.equal?(source)
raise "unchanged" unless source.select!{true}.nil?

merged={x:1}.merge({x:2},{y:3}){|key,left,right| left+right}
raise "merge block" unless merged=={x:3,y:3}
raise "symbol proc" unless [:left,:right].map(&:to_s)==["left","right"]
raise "callback equality" unless [[MutableHashKey.new(3)]].eql?([[MutableHashKey.new(3)]])
puts 'CHIBURU_PROBE_PASS'
