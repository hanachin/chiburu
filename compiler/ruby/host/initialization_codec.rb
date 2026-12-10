# Host-side codec used only while capturing initialization. No Guest codec
# method is installed; runtime conversion is emitted by NativeCodecIR.
module ChiburuWIT
  module InitializationCodec
    module_function
    def encode(t,value)
      k=t.fetch('kind')
      bytes=case k
      when 'u8','u32','s32','s64','f64'
        format={'u8'=>'C','u32'=>'L<','s32'=>'l<','s64'=>'q<','f64'=>'E'}.fetch(k)
        if k=='f64'
          raise TypeError,'WIT number' unless value.is_a?(Integer) || value.is_a?(Float)
        else
          raise TypeError,'WIT integer' unless value.is_a?(Integer)
          lo,hi={'u8'=>[0,255],'u32'=>[0,4294967295],'s32'=>[-2147483648,2147483647],'s64'=>[-(1<<60),(1<<60)-1]}.fetch(k)
          raise RangeError,'WIT integer range' unless (lo..hi).cover?(value)
        end
        [value].pack(format)
      when 'bool'
        raise TypeError,'WIT bool' unless value==true || value==false
        [value ? 1 : 0].pack('C')
      when 'string'
        raise TypeError,'WIT string' unless value.is_a?(String)
        raise ArgumentError,'WIT UTF-8' unless value.dup.force_encoding('UTF-8').valid_encoding?
        [value.bytesize].pack('L<')+value.b
      when 'option' then value.nil? ? "\0".b : "\1".b+encode(t['args'][0],value)
      when 'list'
        if t['args'][0]['kind']=='u8'
          raise TypeError,'WIT bytes' unless value.is_a?(String)
          [value.bytesize].pack('L<')+value.b
        else
          raise TypeError,'WIT list' unless value.is_a?(Array)
          raise RangeError,'WIT list limit' if value.length>4096
          [value.length].pack('L<')+value.map{|v|encode(t['args'][0],v)}.join
        end
      when 'record'
        raise TypeError,'WIT record' unless value.is_a?(Hash)
        raise ArgumentError,'WIT fields' unless value.keys.sort==t['fields'].keys.sort
        t['fields'].map{|key,type|encode(type,value.fetch(key))}.join
      else raise "unsupported initialization type #{k}"
      end
      raise RangeError,'WIT frame limit' if bytes.bytesize>1_048_576
      bytes
    end
    def decode(t,bytes)
      reader=Reader.new(bytes)
      result=reader.read(t)
      raise ArgumentError,'WIT trailing input' unless reader.finished?
      result
    end
    class Reader
      def initialize(bytes)
        raise ArgumentError,'WIT frame limit' if bytes.bytesize>1_048_576
        @bytes=bytes;@position=0
      end
      def finished? = @position==@bytes.bytesize
      def take(n)
        raise ArgumentError,'WIT truncated input' if n<0 || @position+n>@bytes.bytesize
        bytes=@bytes.byteslice(@position,n);@position+=n;bytes
      end
      def read(t)
        k=t.fetch('kind')
        case k
        when 'u8','u32','s32','s64','f64'
          size,format={'u8'=>[1,'C'],'u32'=>[4,'L<'],'s32'=>[4,'l<'],'s64'=>[8,'q<'],'f64'=>[8,'E']}.fetch(k)
          value=take(size).unpack1(format)
          raise RangeError,'WIT integer range' if k=='s64' && !(-(1<<60)...(1<<60)).cover?(value)
          value
        when 'bool','option'
          tag=take(1).unpack1('C');raise ArgumentError,'WIT tag' if tag>1
          k=='bool' ? tag==1 : tag==0 ? nil : read(t['args'][0])
        when 'string','list'
          n=take(4).unpack1('L<')
          if k=='string' || t['args'][0]['kind']=='u8'
            value=take(n)
            if k=='string'
              value.force_encoding('UTF-8');raise ArgumentError,'WIT UTF-8' unless value.valid_encoding?
            end
            value
          else
            raise ArgumentError,'WIT list limit' if n>4096
            Array.new(n){read(t['args'][0])}
          end
        when 'record' then t['fields'].to_h{|name,type|[name,read(type)]}
        else raise "unsupported initialization type #{k}"
        end
      end
    end
  end
end
