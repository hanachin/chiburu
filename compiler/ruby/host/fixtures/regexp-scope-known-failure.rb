require_relative '../regexp'
require_relative '../json'
class RegexpCoreApp
  def inner_scope
    /(b+)/.match('bb')
    raise 'inner backref' unless $1=='bb'
  end
  def captured_scope
    /(x+)/.match('xx')
    -> { $1 }
  end
  def check_backref_scopes
    /(a+)/.match('aa')
    inner_scope
    raise 'caller backref changed' unless $1=='aa'
    1.times { /(c+)/.match('cc') }
    raise 'block backref owner' unless $1=='cc'
    closure=captured_scope
    /(y+)/.match('yy')
    raise 'saved closure backref' unless closure.call=='xx'
    raise 'closure altered caller' unless $1=='yy'
    begin
      raise 'expected'
    rescue RuntimeError
      raise 'rescue backref' unless $1=='yy'
    ensure
      raise 'ensure backref' unless $1=='yy'
    end
  end
  def call(bytes)
    check_backref_scopes
    pattern=Regexp.new('(?<word>a+)',0)
    result=pattern.match('zaa')
    Host::JSON.generate({'names'=>pattern.names,'match'=>result[0],'offset'=>result.begin(0),'test'=>pattern.match?('a')})
  rescue Exception => error
    Host::JSON.generate({'error'=>error.message})
  end
end
Chiburu.run(RegexpCoreApp.new)
