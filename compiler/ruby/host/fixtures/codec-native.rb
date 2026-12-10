require_relative '../application'
class Host::Wire
def self.encode_type_codec_test_0(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= 0 && value <= 255; value.__vm_pack_integer(1,false); end
def self.decode_type_codec_test_0(reader); reader.take(1).__vm_unpack_integer(0,1,false,false); end
def self.encode_type_codec_test_1(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= 0 && value <= 4294967295; value.__vm_pack_integer(4,false); end
def self.decode_type_codec_test_1(reader); reader.take(4).__vm_unpack_integer(0,4,false,false); end
def self.encode_type_codec_test_2(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= -2147483648 && value <= 2147483647; value.__vm_pack_integer(4,false); end
def self.decode_type_codec_test_2(reader); reader.take(4).__vm_unpack_integer(0,4,false,true); end
def self.encode_type_codec_test_3(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= -1152921504606846976 && value <= 1152921504606846975; value.__vm_pack_integer(8,false); end
def self.decode_type_codec_test_3(reader); bytes=reader.take(8); high=bytes.getbyte(7); raise RangeError, 'WIT integer range' if high>=16 && high<240; bytes.__vm_unpack_integer(0,8,false,true); end
def self.encode_type_codec_test_4(value); raise TypeError, 'WIT float' unless value.is_a?(Float) || value.is_a?(Integer); value.__vm_pack_float(8,false); end
def self.decode_type_codec_test_4(reader); reader.take(8).__vm_unpack_float(8,false); end
def self.encode_type_codec_test_5(value); raise TypeError, 'WIT bool' unless value == true || value == false; (value ? 1 : 0).__vm_pack_integer(1,false); end
def self.decode_type_codec_test_5(reader); tag=reader.take(1).getbyte(0); raise ArgumentError, 'WIT bool tag' if tag > 1; tag == 1; end
def self.encode_type_codec_test_6(value); raise TypeError, 'WIT string' unless value.is_a?(String); raise ArgumentError, 'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?; raise RangeError, 'WIT bytes limit' if value.bytesize > 1048576; value.bytesize.__vm_pack_integer(4,false) + value; end
def self.decode_type_codec_test_6(reader); size=reader.take(4).__vm_unpack_integer(0,4,false,false); value=reader.take(size); raise ArgumentError, 'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?; value; end
def self.encode_type_codec_test_7(value); raise TypeError, 'WIT record' unless value.is_a?(Hash); raise ArgumentError, 'WIT record fields' unless value.length == 2 && value.key?("x") && value.key?("y"); encode_type_codec_test_1(value.fetch("x")) + encode_type_codec_test_6(value.fetch("y")); end
def self.decode_type_codec_test_7(reader); {"x" => decode_type_codec_test_1(reader), "y" => decode_type_codec_test_6(reader)}; end
def self.encode_type_codec_test_8(value); raise TypeError, 'WIT list' unless value.is_a?(Array); raise RangeError, 'WIT list limit' if value.length > 4096; out=value.length.__vm_pack_integer(4,false); value.each { |item| out << encode_type_codec_test_1(item) }; out; end
def self.decode_type_codec_test_8(reader); out=[]; reader.count.times { out << decode_type_codec_test_1(reader) }; out; end
def self.encode_type_codec_test_9(value); value.nil? ? 0.__vm_pack_integer(1,false) : 1.__vm_pack_integer(1,false) + encode_type_codec_test_1(value); end
def self.decode_type_codec_test_9(reader); tag=reader.take(1).getbyte(0); raise ArgumentError, 'WIT option tag' if tag > 1; tag == 0 ? nil : decode_type_codec_test_1(reader); end
end
class CodecNativeCheck
 def check(value); raise 'codec mismatch' unless value; end
 def reject(error); begin; yield; rescue error; return; end; raise 'codec accepted invalid input'; end
 def call(env)
begin
@step=0; check(Host::Wire.encode_type_codec_test_0(0)=="\x00")
@step=1; check(Host::Wire.decode_type_codec_test_0(Host::Wire.new("\x00"))==0)
@step=2; check(Host::Wire.encode_type_codec_test_0(255)=="\xFF")
@step=3; check(Host::Wire.decode_type_codec_test_0(Host::Wire.new("\xFF"))==255)
@step=4; reject(ArgumentError){Host::Wire.decode_type_codec_test_0(Host::Wire.new(""))}
@step=5; check(Host::Wire.encode_type_codec_test_1(0)=="\x00\x00\x00\x00")
@step=6; check(Host::Wire.decode_type_codec_test_1(Host::Wire.new("\x00\x00\x00\x00"))==0)
@step=7; check(Host::Wire.encode_type_codec_test_1(4294967295)=="\xFF\xFF\xFF\xFF")
@step=8; check(Host::Wire.decode_type_codec_test_1(Host::Wire.new("\xFF\xFF\xFF\xFF"))==4294967295)
@step=9; reject(ArgumentError){Host::Wire.decode_type_codec_test_1(Host::Wire.new("\x00\x00\x00"))}
@step=10; check(Host::Wire.encode_type_codec_test_2(-2147483648)=="\x00\x00\x00\x80")
@step=11; check(Host::Wire.decode_type_codec_test_2(Host::Wire.new("\x00\x00\x00\x80"))==-2147483648)
@step=12; check(Host::Wire.encode_type_codec_test_2(-1)=="\xFF\xFF\xFF\xFF")
@step=13; check(Host::Wire.decode_type_codec_test_2(Host::Wire.new("\xFF\xFF\xFF\xFF"))==-1)
@step=14; check(Host::Wire.encode_type_codec_test_2(2147483647)=="\xFF\xFF\xFF\x7F")
@step=15; check(Host::Wire.decode_type_codec_test_2(Host::Wire.new("\xFF\xFF\xFF\x7F"))==2147483647)
@step=16; reject(ArgumentError){Host::Wire.decode_type_codec_test_2(Host::Wire.new("\x00\x00\x00"))}
@step=17; check(Host::Wire.encode_type_codec_test_3(-1152921504606846976)=="\x00\x00\x00\x00\x00\x00\x00\xF0")
@step=18; check(Host::Wire.decode_type_codec_test_3(Host::Wire.new("\x00\x00\x00\x00\x00\x00\x00\xF0"))==-1152921504606846976)
@step=19; check(Host::Wire.encode_type_codec_test_3(-1)=="\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF")
@step=20; check(Host::Wire.decode_type_codec_test_3(Host::Wire.new("\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF"))==-1)
@step=21; check(Host::Wire.encode_type_codec_test_3(0)=="\x00\x00\x00\x00\x00\x00\x00\x00")
@step=22; check(Host::Wire.decode_type_codec_test_3(Host::Wire.new("\x00\x00\x00\x00\x00\x00\x00\x00"))==0)
@step=23; check(Host::Wire.encode_type_codec_test_3(1152921504606846975)=="\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x0F")
@step=24; check(Host::Wire.decode_type_codec_test_3(Host::Wire.new("\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x0F"))==1152921504606846975)
@step=25; reject(ArgumentError){Host::Wire.decode_type_codec_test_3(Host::Wire.new("\x00\x00\x00\x00\x00\x00\x00"))}
@step=26; check(Host::Wire.encode_type_codec_test_4(-1.5)=="\x00\x00\x00\x00\x00\x00\xF8\xBF")
@step=27; check(Host::Wire.decode_type_codec_test_4(Host::Wire.new("\x00\x00\x00\x00\x00\x00\xF8\xBF"))==-1.5)
@step=28; check(Host::Wire.encode_type_codec_test_4(-0.0)=="\x00\x00\x00\x00\x00\x00\x00\x80")
@step=29; check(Host::Wire.decode_type_codec_test_4(Host::Wire.new("\x00\x00\x00\x00\x00\x00\x00\x80"))==-0.0)
@step=30; check(Host::Wire.encode_type_codec_test_4(1.5)=="\x00\x00\x00\x00\x00\x00\xF8?")
@step=31; check(Host::Wire.decode_type_codec_test_4(Host::Wire.new("\x00\x00\x00\x00\x00\x00\xF8?"))==1.5)
@step=32; reject(ArgumentError){Host::Wire.decode_type_codec_test_4(Host::Wire.new("\x00\x00\x00\x00\x00\x00\x00"))}
@step=33; check(Host::Wire.encode_type_codec_test_5(false)=="\x00")
@step=34; check(Host::Wire.decode_type_codec_test_5(Host::Wire.new("\x00"))==false)
@step=35; check(Host::Wire.encode_type_codec_test_5(true)=="\x01")
@step=36; check(Host::Wire.decode_type_codec_test_5(Host::Wire.new("\x01"))==true)
@step=37; reject(ArgumentError){Host::Wire.decode_type_codec_test_5(Host::Wire.new("\x02"))}
@step=38; reject(ArgumentError){Host::Wire.decode_type_codec_test_9(Host::Wire.new("\x02"))}
@step=39; reject(RangeError){Host::Wire.decode_type_codec_test_3(Host::Wire.new("\x00\x00\x00\x00\x00\x00\x00\x10"))}
@step=40; reject(RangeError){Host::Wire.decode_type_codec_test_3(Host::Wire.new("\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xEF"))}
@step=41; reject(RangeError){Host::Wire.encode_type_codec_test_1(-1)}
@step=42; reject(RangeError){Host::Wire.encode_type_codec_test_1(4294967296)}
@step=43; reject(TypeError){Host::Wire.encode_type_codec_test_1('1')}
@step=44; reject(ArgumentError){Host::Wire.encode_type_codec_test_6("\xff") }
@step=45; reject(ArgumentError){Host::Wire.decode_type_codec_test_6(Host::Wire.new("\x01\x00\x00\x00\xff"))}
@step=46; reject(ArgumentError){Host::Wire.encode_type_codec_test_7({'x'=>1,'z'=>'v'})}
@step=47; reject(ArgumentError){Host::Wire.encode_type_codec_test_7({'x'=>1,'y'=>'v','z'=>2})}
@step=48; reject(RangeError){Host::Wire.encode_type_codec_test_8(Array.new(4097,0))}
@step=49; reject(ArgumentError){Host::Wire.decode_type_codec_test_8(Host::Wire.new("\x01\x10\x00\x00"))}
@step=50; check(Host::Wire.encode_type_codec_test_7({'x'=>7,'y'=>"a\0b"})=="\a\x00\x00\x00\x03\x00\x00\x00a\x00b")
@step=51; check(Host::Wire.decode_type_codec_test_7(Host::Wire.new("\a\x00\x00\x00\x03\x00\x00\x00a\x00b"))=={'x'=>7,'y'=>"a\0b"})
[200,{'content-type'=>'text/plain'},['52 codec checks passed']]
rescue Exception => e
[500,{'content-type'=>'text/plain'},[@step.to_s+':'+e.class.to_s+':'+e.message.to_s]]
end
end
end
Chiburu.run(Host::Rack::Application.new(CodecNativeCheck.new))
