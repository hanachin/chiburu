# One typed Regexp service process per capture; no guest objects or proof are cached.
require 'open3'
module ChiburuWIT
 class InitializationPeer
  MAX_BYTES=1_048_576
  class Error < StandardError; end
  def initialize(node,script)
   @input,@output,@errors,@wait=Open3.popen3(node,script,'--server')
   [@input,@output,@errors].each(&:binmode);@input.sync=true
   @diagnostic=''.b
   @drain=Thread.new do
    while (chunk=@errors.read(8192))
     @diagnostic << chunk.byteslice(0,[4096-@diagnostic.bytesize,0].max)
    end
   rescue IOError
   end
  end
  def call(operation,bytes)
   raise Error,'initialization Regexp request limit' if bytes.bytesize>MAX_BYTES
   @input.write([operation,bytes.bytesize].pack('L<L<')+bytes)
   status,length=read_exact(8).unpack('L<L<')
   raise Error,'invalid initialization Regexp response' unless [0,1].include?(status) && length<=MAX_BYTES
   result=read_exact(length)
   raise Error,result.force_encoding(Encoding::UTF_8) if status==1
   result
  rescue IOError,EOFError,Errno::EPIPE=>error
   raise Error,"initialization Regexp service stopped: #{error.message} #{@diagnostic}"
  end
  def close
   @input.close unless @input.closed?
   unless @wait.join(2)
    Process.kill('TERM',@wait.pid) rescue Errno::ESRCH
    unless @wait.join(2)
     Process.kill('KILL',@wait.pid) rescue Errno::ESRCH
    end
    @wait.join
   end
  ensure
   [@input,@output,@errors].each{|io|io.close unless io.closed? rescue IOError}
   @drain.join
  end
  private
  def read_exact(length)
   output=''.b
   while output.bytesize<length
    chunk=@output.read(length-output.bytesize)
    raise EOFError,'short typed response' unless chunk
    output << chunk
   end
   output
  end
 end
end
