require_relative '../../wire'
class Host::Wire
def self.encode_type_shared_bytes(value); raise TypeError, 'WIT bytes' unless value.is_a?(String); raise RangeError, 'WIT bytes limit' if value.bytesize > 1048576; value.bytesize.__vm_pack_integer(4,false) + value; end
end
