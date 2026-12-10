# Guest-side byte cursor. It never crosses the Host boundary as a Ruby object.
class Host
  class Wire
    def initialize(bytes)
      @bytes = bytes
      @offset = 0
    end
    def take(size)
      raise ArgumentError, 'WIT buffer bounds' if size < 0 || size > 1048576 || @offset + size > @bytes.bytesize
      value = @bytes.byteslice(@offset, size)
      @offset += size
      value
    end
    def count
      count = take(4).__vm_unpack_integer(0,4,false,false)
      raise ArgumentError, 'WIT list limit' if count > 4096
      count
    end
    def finish
      raise ArgumentError, 'WIT trailing bytes' unless @offset == @bytes.bytesize
      true
    end
  end
end
