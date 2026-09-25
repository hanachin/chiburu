a = Range.new(1, 10)
b = a.dup
raise 'copy identity' if a.equal?(b)
raise 'copy equality' unless a == b && a.eql?(b) && a.hash == b.hash
raise 'numeric equality' unless a == Range.new(1.0, 10.0)
raise 'strict numeric equality' if a.eql?(Range.new(1.0, 10.0))
raise 'exclude' if a == (1...10)
raise 'endless last (core)' unless (1..).last.nil?
raise 'beginless' unless (..3).first.nil? && (..3).include?(-10)
raise 'display' unless ('a'...'b').inspect == '"a"..."b"'
raise 'endless display' unless (1..).to_s == '1..'
begin
  (1..2).__send__(:initialize_copy, 2..3)
  raise 'reinitialization allowed'
rescue NameError
end
puts 'CHIBURU_PROBE_PASS'
