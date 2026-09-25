e = Exception.new
raise 'default inspect' unless e.inspect == 'Exception'
raise 'explicit inspect' unless Exception.new('Exception').inspect == '#<Exception: Exception>'
raise 'same exception' unless e.exception.equal?(e) && e.exception(e).equal?(e)
copy = e.exception('changed')
raise 'copy' unless copy != e && copy.message == 'changed'
e.__send__(:initialize, 'updated')
raise 'initialize' unless e.message == 'updated'
e = NameError.new('missing', :target)
raise 'name' unless e.name == :target
raise 'copy name' unless e.exception('copy').name == :target
begin
  absent_method(1, :two)
rescue NoMethodError => error
  raise 'args' unless error.args == [1, :two] && error.name == :absent_method
end
begin
  begin
    raise SyntaxError
  rescue StandardError
    raise 'wrong parent'
  end
rescue ScriptError
end
def helper_for_ensure
  nil
end
def return_through_ensure
  1.times do
    begin
      return :answer
    ensure
      helper_for_ensure
    end
  end
end
raise 'ensure return' unless return_through_ensure == :answer
raise 'range interpolation' unless "x#{1..2}" == 'x1..2'
puts 'CHIBURU_PROBE_PASS'
