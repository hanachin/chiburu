require_relative '../generated/stdio'
class RescueApp
  def call(bytes)
    answer=''
    begin
      Host::Stdio.read(1)
      answer='unexpected'
    rescue RuntimeError
      answer='rescued'
    ensure
      Host::Stdio.write('ensure')
    end
    answer
  end
end
Chiburu.run(RescueApp.new)
