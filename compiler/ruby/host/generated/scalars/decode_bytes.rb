require_relative '../../wire'
class Host::Wire
def self.decode_type_shared_bytes(reader); reader.take(reader.take(4).__vm_unpack_integer(0,4,false,false)); end
end
