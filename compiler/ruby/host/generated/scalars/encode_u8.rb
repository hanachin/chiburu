require_relative '../../wire'
class Host::Wire
def self.encode_type_shared_u8(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= 0 && value <= 255; value.__vm_pack_integer(1,false); end
end
