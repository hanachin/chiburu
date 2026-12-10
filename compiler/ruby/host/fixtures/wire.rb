require_relative '../generated/clock'
require_relative '../generated/stdio'
class WireApp
 def call(bytes)
  value = Host::Clock.now
  data = Host::Stdio.read(8)
  count = Host::Stdio.write(data)
  [value,count].pack('q<q<') + data
 end
end
Chiburu.run(WireApp.new)
