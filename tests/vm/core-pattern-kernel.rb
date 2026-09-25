class PatternHash < Hash
  def [](key); raise 'pattern called []'; end
  def key?(key); raise 'pattern called key?'; end
end
h = PatternHash.new
h[:a] = nil
h[:b] = 2
raise unless h.__pat_values([:a, :b]) == [nil, 2]
raise unless h.__pat_values([:missing]) == false
raise unless h.__pat_values([]) == []
raise unless h.__except([:a]) == {b: 2}
raise unless h.size == 2
begin
  h.__pat_values(nil)
  raise 'non-array keys accepted'
rescue TypeError
end
class PatternKey
  def initialize(id); @id = id; end
  def id; @id; end
  def hash; 7; end
  def eql?(other); other.is_a?(PatternKey) && @id == other.id; end
  def ==(other); eql?(other); end
end
keys = {}
keys[PatternKey.new(1)] = :found
raise unless keys.__pat_values([PatternKey.new(1)]) == [:found]
raise unless keys.__pat_values([PatternKey.new(2)]) == false
raise unless keys.__except([PatternKey.new(1)]) == {}

module Kernel
  alias_method :saved_command, :`
  define_method(:`) { |command| command }
end
raise unless `interpolated #{3}` == 'interpolated 3'
class CommandUser
  def run; `from object`; end
end
raise unless CommandUser.new.run == 'from object'
module Kernel
  alias_method :`, :saved_command
end
begin
  `disabled`
  raise 'command did not raise'
rescue StandardError
  raise 'NotImplementedError incorrectly inherits StandardError'
rescue ScriptError => e
  raise unless e.class == NotImplementedError
end
raise unless NotImplementedError.superclass == ScriptError
puts 'CHIBURU_PROBE_PASS'
