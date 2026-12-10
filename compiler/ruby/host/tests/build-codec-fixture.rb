require_relative '../generate'
g=ChiburuWIT::GuestGenerator.new(nil,only:'codec_test')
types=%w[u8 u32 s32 s64 f64 bool string].to_h{|kind|[kind,g.type({'kind'=>kind})]}
record=g.type({'kind'=>'record','fields'=>{'x'=>{'kind'=>'u32'},'y'=>{'kind'=>'string'}}})
list=g.type({'kind'=>'list','args'=>[{'kind'=>'u32'}]})
option=g.type({'kind'=>'option','args'=>[{'kind'=>'u32'}]})
rows=[]
{'u8'=>[0,255],'u32'=>[0,4294967295],'s32'=>[-2147483648,-1,2147483647],'s64'=>[-(1<<60),-1,0,(1<<60)-1],'f64'=>[-1.5,-0.0,1.5]}.each do |kind,values|
 format={'u8'=>'C','u32'=>'L<','s32'=>'l<','s64'=>'q<','f64'=>'E'}.fetch(kind)
 values.each do |value|
  bytes=[value].pack(format).dump;t=types.fetch(kind)
  rows<<"check(Host::Wire.encode_#{t}(#{value.inspect})==#{bytes})"
  rows<<"check(Host::Wire.decode_#{t}(Host::Wire.new(#{bytes}))==#{value.inspect})"
 end
 rows<<"reject(ArgumentError){Host::Wire.decode_#{types[kind]}(Host::Wire.new(#{([0].pack(format)[0...-1]).dump}))}"
end
[false,true].each_with_index do |value,n|
 t=types['bool'];rows<<"check(Host::Wire.encode_#{t}(#{value})==#{[n].pack('C').dump})";rows<<"check(Host::Wire.decode_#{t}(Host::Wire.new(#{[n].pack('C').dump}))==#{value})"
end
rows<<"reject(ArgumentError){Host::Wire.decode_#{types['bool']}(Host::Wire.new(\"\\x02\"))}"
rows<<"reject(ArgumentError){Host::Wire.decode_#{option}(Host::Wire.new(\"\\x02\"))}"
[1<<60,-(1<<60)-1].each do |value|
 rows<<"reject(RangeError){Host::Wire.decode_#{types['s64']}(Host::Wire.new(#{[value].pack('q<').dump}))}"
end
rows<<"reject(RangeError){Host::Wire.encode_#{types['u32']}(-1)}"
rows<<"reject(RangeError){Host::Wire.encode_#{types['u32']}(4294967296)}"
rows<<"reject(TypeError){Host::Wire.encode_#{types['u32']}('1')}"
rows<<"reject(ArgumentError){Host::Wire.encode_#{types['string']}(\"\\xff\") }"
rows<<"reject(ArgumentError){Host::Wire.decode_#{types['string']}(Host::Wire.new(\"\\x01\\x00\\x00\\x00\\xff\"))}"
rows<<"reject(ArgumentError){Host::Wire.encode_#{record}({'x'=>1,'z'=>'v'})}"
rows<<"reject(ArgumentError){Host::Wire.encode_#{record}({'x'=>1,'y'=>'v','z'=>2})}"
rows<<"reject(RangeError){Host::Wire.encode_#{list}(Array.new(4097,0))}"
rows<<"reject(ArgumentError){Host::Wire.decode_#{list}(Host::Wire.new(\"\\x01\\x10\\x00\\x00\"))}"
expected=[7,3].pack('L<L<')+'a'+"\0"+'b'
rows<<"check(Host::Wire.encode_#{record}({'x'=>7,'y'=>\"a\\0b\"})==#{expected.dump})"
rows<<"check(Host::Wire.decode_#{record}(Host::Wire.new(#{expected.dump}))=={'x'=>7,'y'=>\"a\\0b\"})"
source="require_relative '../application'\nrequire_relative '../wire'\nclass Host::Wire\n#{g.instance_variable_get(:@defs).join("\n")}\nend\n"
source+="class CodecNativeCheck\n def check(value); raise 'codec mismatch' unless value; end\n def reject(error); begin; yield; rescue error; return; end; raise 'codec accepted invalid input'; end\n def call(env)\nbegin\n#{rows.each_with_index.map{|r,i|"@step=#{i}; #{r}"}.join("\n")}\n[200,{'content-type'=>'text/plain'},['#{rows.length} codec checks passed']]\nrescue Exception => e\n[500,{'content-type'=>'text/plain'},[@step.to_s+':'+e.class.to_s+':'+e.message.to_s]]\nend\nend\nend\nChiburu.run(Host::Rack::Application.new(CodecNativeCheck.new))\n"
File.write(File.join(__dir__,'../fixtures/codec-native.rb'),source)
puts "generated #{rows.length} independent byte-vector and rejection checks"
