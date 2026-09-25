log = []
value = catch(:outer) do
  begin
    catch(:inner) do
      begin
        throw :outer, 42
      rescue Exception
        raise 'throw was rescued'
      ensure
        log << :inner
      end
    end
  ensure
    log << :outer
  end
end
raise unless value == 42 && log == [:inner, :outer]
value = catch(:x) do
  begin
    throw :x, :first
  ensure
    throw :x, :replacement
  end
end
raise unless value == :replacement
begin
  catch(:x) do
    begin
      throw :x
    ensure
      raise 'ensure error'
    end
  end
  raise 'ensure exception was swallowed'
rescue RuntimeError => e
  raise unless e.message == 'ensure error'
end
raise unless catch(0.5) { throw 0.5, :float } == :float
begin
  catch(:x)
  raise 'missing block accepted'
rescue NoMethodError
end
tag = 'tag'
begin
  catch('tag') { throw tag, :value }
  raise 'equal strings matched by value'
rescue UncaughtThrowError => e
  raise unless e.tag.equal?(tag) && e.value == :value
  raise unless e.is_a?(ArgumentError)
end
error = UncaughtThrowError.new(:sample, 7)
raise 'throw error constructor' unless error.tag == :sample && error.value == 7 && error.message == 'uncaught throw :sample'
puts 'CHIBURU_PROBE_PASS' 
