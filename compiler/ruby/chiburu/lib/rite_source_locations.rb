# frozen_string_literal: true
module ChiburuPrototype
  class RiteLite
    # Retain one definition location, rather than a full per-instruction map.
    def read_source_locations(pos, finish)
      count=u16(pos);pos+=2
      files=Array.new(count) do
        length=u16(pos);pos+=2
        name=slice(pos,length).force_encoding(Encoding::UTF_8);pos+=length;name
      end
      @records.each do |record|
        size=u32(pos);stop=pos+size;pos+=4
        raise ArgumentError,'bad DBG record length' if size<6 || stop>finish
        count=u16(pos);pos+=2
        count.times do
          start=u32(pos);file=u16(pos+4);entries=u32(pos+6);kind=@bytes.getbyte(pos+10);pos+=11
          line=nil;points=[]
          case kind
          when 0
            lines=Array.new(entries){|index|u16(pos+index*2)}
            points=lines.each_with_index.map{|value,index|[start+index,value]}
            line=lines.first
            pos+=entries*2
          when 1
            points=Array.new(entries){|index|[u32(pos+index*6),u16(pos+index*6+4)]}
            line=points.first&.last
            pos+=entries*6
          when 2
            packed_stop=pos+entries;values=[]
            while pos<packed_stop
              value=0;shift=0
              loop do
                raise ArgumentError,'bad DBG packed map' if pos>=packed_stop || shift>=35
                byte=@bytes.getbyte(pos);pos+=1;value|=(byte&127)<<shift;shift+=7
                break if byte&128==0
              end
              values<<value
            end
            pc=0
            current_line=0
            values.each_slice(2) do |pc_delta,line_delta|
              break unless line_delta
              pc+=pc_delta
              current_line=(current_line+line_delta)&0xffff_ffff
              points << [pc,current_line]
            end
            line=points.first&.last
          else raise ArgumentError,'unknown DBG line map'
          end
          record[:debug_source_maps] ||= []
          record[:debug_source_maps] << {'start'=>start,'file'=>files.fetch(file),'points'=>points}
          record[:source_location]=[files.fetch(file),line] if start==0 && line && !record[:source_location]
        end
        raise ArgumentError,'bad DBG record bounds' unless pos==stop
      end
      raise ArgumentError,'bad DBG section length' unless pos==finish
    end
  end
end
