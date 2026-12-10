require_relative '../../wire'
class Host::Wire
def self.decode_type_shared_u8(reader); reader.take(1).__vm_unpack_integer(0,1,false,false); end
end
