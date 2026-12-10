require_relative '../regexp'
require_relative '../json'
class RegexpInitApp
  PATTERN=Regexp.new('(?<word>a+)',0)
  raise 'initialization Host metadata mismatch' unless PATTERN.names==['word']
  def call(bytes)
    Host::JSON.generate({'names'=>PATTERN.names,'match'=>PATTERN.match?('zaa')})
  end
end
Chiburu.run(RegexpInitApp.new)
