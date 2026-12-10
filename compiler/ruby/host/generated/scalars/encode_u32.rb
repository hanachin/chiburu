require_relative '../../wire'
class Host::Wire
def self.encode_type_shared_u32(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= 0 && value <= 4294967295; value.__vm_pack_integer(4,false); end
end
