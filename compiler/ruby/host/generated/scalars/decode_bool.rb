require_relative '../../wire'
class Host::Wire
def self.decode_type_shared_bool(reader); tag=reader.take(1).getbyte(0); raise ArgumentError, 'WIT bool tag' if tag > 1; tag == 1; end
end
