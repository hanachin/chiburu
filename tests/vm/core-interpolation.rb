h = {x: "y\n"}
raise unless "a#{h}b" == "a{x: \"y\\n\"}b"
raise unless "#{[1, 'x', nil]}" == '[1, "x", nil]'
raise unless "#{1.5}" == '1.5'
raise unless "#{nil}:#{false}:#{true}" == ':false:true'
raise unless "#{h}" == "#{h}"
class InterpolationHash < Hash
  def to_s; 'custom'; end
end
raise unless "#{InterpolationHash.new}" == 'custom'
o = Object.new
word = 'captured'
o.singleton_class.define_method(:to_s) { word }
raise unless "#{o}" == 'captured'
puts 'CHIBURU_PROBE_PASS' 
