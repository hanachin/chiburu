class ReturningRescue
  def initialize
    @values = [5]
    $returning_values = @values
    captured = @values
    @read = -> { captured }
  end

  def operation(text, selector)
    text.public_send(selector)
  end

  def call(env)
    values = @read.call
    values << env['PATH_INFO'].bytesize
    Host::Stdio.write('before')
    input = env['PATH_INFO'] + '!'
    selector = env['HTTP_X_METHOD']
    begin
      text = operation(input, selector)
    rescue NameError => err
      Host::Stdio.write('rescue')
      values << 17
      text = err.message
    end
    Host::Stdio.write('after')
    [200, {}, [@values[0].to_s, '/', $returning_values[1].to_s, '/', values[-1].to_s, '/', values.size.to_s, '/', text]]
  end
end

Chiburu.run(ReturningRescue.new)
