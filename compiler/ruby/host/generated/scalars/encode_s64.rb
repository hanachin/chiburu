require_relative '../../wire'
class Host::Wire
def self.encode_type_shared_s64(value); raise TypeError, 'WIT integer' unless value.is_a?(Integer); raise RangeError, 'WIT range' unless value >= -1152921504606846976 && value <= 1152921504606846975; value.__vm_pack_integer(8,false); end
end
