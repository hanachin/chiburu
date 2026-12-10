require_relative '../../wire'
class Host::Wire
def self.decode_type_shared_string(reader); size=reader.take(4).__vm_unpack_integer(0,4,false,false); value=reader.take(size); raise ArgumentError, 'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?; value; end
end
