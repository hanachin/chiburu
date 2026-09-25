# Static Regexp prototype. The build tool supplies Regexp.compile.
# No pattern compiler exists in the VM.
class Regexp
  IGNORECASE = 1
  EXTENDED = 2
  MULTILINE = 4

  def initialize(id, source, options)
    @id = id
    @source = source.dup.freeze
    @options = options
  end

  def source; @source.dup; end
  def options; @options; end
  def casefold?; (@options & IGNORECASE) != 0; end

  def __search(string, pos = 0)
    return nil if string.nil?
    raise TypeError, 'expected String' unless string.is_a?(String)
    pos += string.length if pos < 0
    return nil if pos < 0 || pos > string.length
    offset = string[0, pos].bytesize
    spans = Host.read('regexp://match/data', [@id, string, offset])
    return nil unless spans
    MatchData.new(self, string, spans)
  end

  def match(string, pos = 0)
    result = __search(string, pos)
    __chiburu_backref_set(result)
    result && block_given? ? yield(result) : result
  end
  def match?(string, pos = 0)
    return false if string.nil?
    raise TypeError, 'expected String' unless string.is_a?(String)
    Host.read('regexp://match', [@id, string, pos])
  end
  def =~(string)
    result = __search(string, 0)
    __chiburu_backref_set(result)
    result ? result.begin(0) : nil
  end
  def ===(string)
    result = string.is_a?(String) ? __search(string, 0) : nil
    __chiburu_backref_set(result)
    !result.nil?
  end
  def self.last_match(index = nil)
    result = __chiburu_backref_get
    index.nil? || result.nil? ? result : result.__group(index)
  end
end

class MatchData
  def initialize(regexp, string, spans)
    @regexp = regexp
    @string = string.dup.freeze
    @spans = spans
  end
  def regexp; @regexp; end
  def string; @string; end
  def size; @spans.size; end
  alias length size
  def [](index)
    span = @spans[index]
    span ? @string.byteslice(span[0], span[1] - span[0]) : nil
  end
  def __group(index)
    span = @spans[index]
    span ? @string.byteslice(span[0], span[1] - span[0]) : nil
  end
  def to_a
    result = []
    index = 0
    while index < size
      result << self[index]
      index += 1
    end
    result
  end
  def captures
    result = []
    index = 1
    while index < size
      result << self[index]
      index += 1
    end
    result
  end
  def to_s; self[0]; end
  def byteoffset(index)
    raise IndexError, 'capture index out of range' if index < 0 || index >= size
    span = @spans[index]
    span ? span.dup : [nil, nil]
  end
  def offset(index)
    pair = byteoffset(index)
    first = pair[0]
    last = pair[1]
    [first ? @string.byteslice(0, first).length : nil,
     last ? @string.byteslice(0, last).length : nil]
  end
  def begin(index); offset(index)[0]; end
  def end(index); offset(index)[1]; end
  def pre_match; @string.byteslice(0, @spans[0][0]); end
  def post_match; @string.byteslice(@spans[0][1], @string.bytesize - @spans[0][1]); end
  def __pre_match; @string.byteslice(0, @spans[0][0]); end
  def __post_match; @string.byteslice(@spans[0][1], @string.bytesize - @spans[0][1]); end
  def __last_group
    index = @spans.size - 1
    while index > 0
      value = __group(index)
      return value if value
      index -= 1
    end
    nil
  end
end

class String
  def =~(regexp)
    result = regexp.__search(self, 0)
    __chiburu_backref_set(result)
    result ? result.begin(0) : nil
  end
  def match(regexp, pos = 0)
    result = regexp.__search(self, pos)
    __chiburu_backref_set(result)
    result && block_given? ? yield(result) : result
  end
  def match?(regexp, pos = 0); regexp.match?(self, pos); end
end
