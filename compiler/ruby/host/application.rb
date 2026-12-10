require_relative 'generated/application'
require_relative 'generated/stdio'
class Host::Rack
  class Input
    def initialize(bytes); @bytes=bytes; @position=0; end
    def read(length=nil,buffer=nil)
      raise ArgumentError, 'negative length' if length && length<0
      count=length || @bytes.bytesize-@position
      value=if length && length>0 && @position>=@bytes.bytesize; nil
        else; @bytes.byteslice(@position,count) || ''; end
      @position+=value.bytesize if value
      if buffer
        buffer.replace(value || '')
        return value ? buffer : nil
      end
      value
    end
    def gets
      return nil if @position>=@bytes.bytesize
      start=@position
      @position+=1 while @position<@bytes.bytesize && @bytes.getbyte(@position)!=10
      @position+=1 if @position<@bytes.bytesize
      @bytes.byteslice(start,@position-start)
    end
    def each
      while (line=gets); yield line; end
      self
    end
    def rewind; @position=0; 0; end
    def close; nil; end
  end
  class Errors
    def write(bytes); Host::Stdio.write(bytes); end
    def puts(bytes); write(bytes.to_s+"\n"); nil; end
    def flush; nil; end
  end
  class Application
    def initialize(app); @app=app; end
    def call(bytes)
      request=ApplicationCodec.decode(bytes)
      env={}
      request['fields'].each do |field|
        name=field['name']
        raise ArgumentError, 'reserved or duplicate Rack field' if name.start_with?('rack.') || env.key?(name)
        env[name]=field['value']
      end
      env['rack.input']=Input.new(request['body'])
      env['rack.errors']=Errors.new
      env['rack.version']=[1,3]
      env['rack.url_scheme']=env.delete('CHIBURU_URL_SCHEME') || 'http'
      env['rack.multithread']=false
      env['rack.multiprocess']=false
      env['rack.run_once']=true
      response=@app.call(env)
      raise TypeError, 'Rack response tuple' unless response.is_a?(Array) && response.length==3
      status,headers,body=response
      begin
        raise TypeError, 'Rack status' unless status.is_a?(Integer) && status>=100 && status<=599
        raise TypeError, 'Rack headers' unless headers.is_a?(Hash)
        fields=[]
        headers.each do |name,value|
          raise TypeError, 'Rack header type' unless name.is_a?(String)
          values=value.is_a?(Array) ? value : [value]
          i=0
          while i<values.length
            part=values[i]
            raise TypeError, 'Rack header type' unless part.is_a?(String)
            fields << {'name'=>name,'value'=>part}
            i+=1
          end
        end
        output=''
        body.each do |part|
          raise TypeError, 'Rack body chunk' unless part.is_a?(String)
          raise RangeError, 'Rack body limit' if output.bytesize+part.bytesize>1048576
          output+=part
        end
        ApplicationCodec.encode({'status'=>status,'headers'=>fields,'body'=>output})
      ensure
        body.close if body.respond_to?(:close)
      end
    end
  end
end
