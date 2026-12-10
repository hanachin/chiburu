require_relative '../regexp'
require_relative '../json'
class RegexpCoreApp
  def call(bytes)
    pattern=Regexp.new('(?<word>a+)',0)
    result=pattern.match('zaa')
    Host::JSON.generate({'names'=>pattern.names,'match'=>result[0],'offset'=>result.begin(0),'test'=>pattern.match?('a')})
  end
end
Chiburu.run(RegexpCoreApp.new)
