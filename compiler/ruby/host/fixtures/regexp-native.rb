require_relative '../regexp'
require_relative '../json'
class RegexpNativeApp
  def call(bytes)
    pattern=/a+/
    fields='a,b,c'.split(/,/)
    Host::JSON.generate({'match'=>pattern.match?('zaa'),'split'=>fields})
  end
end
Chiburu.run(RegexpNativeApp.new)
