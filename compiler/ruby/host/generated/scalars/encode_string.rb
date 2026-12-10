require_relative '../../wire'
class Host::Wire
def self.encode_type_shared_string(value); raise TypeError, 'WIT string' unless value.is_a?(String); raise ArgumentError, 'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?; raise RangeError, 'WIT bytes limit' if value.bytesize > 1048576; value.bytesize.__vm_pack_integer(4,false) + value; end
end
