require_relative '../../wire'
class Host::Wire
def self.decode_type_shared_s64(reader); bytes=reader.take(8); high=bytes.getbyte(7); raise RangeError, 'WIT integer range' if high>=16 && high<240; bytes.__vm_unpack_integer(0,8,false,true); end
end
