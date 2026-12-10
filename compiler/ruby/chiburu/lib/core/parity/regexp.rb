# Static Regexp prototype. The build tool supplies Regexp.compile.
# No pattern compiler exists in the VM.
class Regexp
  IGNORECASE = 1
  EXTENDED = 2
  MULTILINE = 4
  FIXEDENCODING = 16
  NOENCODING = 32

  def initialize(source, options = 0)
    if source.__core_type(Regexp)
      raise ArgumentError, 'flags given' unless options == 0
      options = source.options
      source = source.source
    end
    raise TypeError, 'expected String' unless source.__core_type(String)
    if options.__core_type(String)
      options = options.__core_regexp_options
    end
    raise TypeError, 'expected Integer options' unless options.__core_type(Integer)
    allowed = IGNORECASE | EXTENDED | MULTILINE | FIXEDENCODING | NOENCODING
    raise ArgumentError, 'unsupported Regexp options' if options < 0 || (options & ~allowed) != 0 || (options & FIXEDENCODING) != 0 && (options & NOENCODING) != 0
    @source=source.dup.freeze
    @options=options
    __host_metadata
  end
  def self.compile(source, options=0); new(source,options); end

  # Quote a String so it matches itself when used as a Regexp source.
  def self.escape(pattern)
    string=pattern.__core_type(String) ? pattern : (pattern.__core_type(Symbol) ? pattern.__core_symbol_text : pattern.__to_str)
    raise TypeError, 'no implicit conversion into String' unless string.__core_type(String)
    escaped=''
    index=0
    while index<string.length
      char=string[index]
      case char
      when ' '; escaped=escaped+'\\ '
      when "\t"; escaped=escaped+'\\t'
      when "\n"; escaped=escaped+'\\n'
      when "\r"; escaped=escaped+'\\r'
      when "\f"; escaped=escaped+'\\f'
      when "\v"; escaped=escaped+'\\v'
      else
        escaped=escaped+'\\' if '\\.^$|?*+()[]{}#-'.include?(char)
        escaped=escaped+char
      end
      index+=1
    end
    escaped.__core_string_force_encoding(string.ascii_only? ? 2 : (string.__core_string_binary? ? true : false))
  end
  class << self
    alias quote escape
  end

  # Regexp.union is used by portable path parsers to combine separator
  # strings. String inputs are quoted byte-for-byte; Regexp inputs retain
  # their options in scoped inline modifiers so one member cannot change the
  # flags of the others.
  def self.union(*patterns)
    patterns=patterns[0] if patterns.length==1 && patterns[0].__core_type(Array)
    return new('(?!)') if patterns.empty?
    return patterns[0] if patterns.length==1 && patterns[0].__core_type(Regexp)
    parts=[]
    patterns.each do |pattern|
      if pattern.__core_type(Regexp)
        source=pattern.source
        options=pattern.options
        enabled='';disabled=''
        enabled+='m' if (options & MULTILINE)!=0
        enabled+='i' if (options & IGNORECASE)!=0
        enabled+='x' if (options & EXTENDED)!=0
        disabled+='m' if (options & MULTILINE)==0
        disabled+='i' if (options & IGNORECASE)==0
        disabled+='x' if (options & EXTENDED)==0
        parts << '(?'+enabled+'-'+disabled+':'+source+')'
      else
        parts << escape(pattern)
      end
    end
    new(parts.join('|'))
  end

  def source; @source.dup; end
  # Regexp interpolation uses this scoped representation so the nested
  # expression's options do not leak into its containing regexp.
  def to_s
    flags=options
    enabled='';disabled=''
    enabled+='i' if (flags & IGNORECASE)!=0
    enabled+='x' if (flags & EXTENDED)!=0
    enabled+='m' if (flags & MULTILINE)!=0
    disabled+='m' if (flags & MULTILINE)==0
    disabled+='i' if (flags & IGNORECASE)==0
    disabled+='x' if (flags & EXTENDED)==0
    modifier=enabled.empty? ? '-'+disabled : (disabled.empty? ? enabled : enabled+'-'+disabled)
    '(?'+modifier+':'+source+')'
  end
  def __host_metadata
    Host.read('regexp://metadata', [@source,@options])
  end
  def options; __host_metadata[0]; end
  def names; __host_metadata[3]; end
  def named_captures
    captures=__host_metadata[4]
    result={}
    captures.each{|name,indices|result[name]=indices.dup}
    result
  end
  def encoding
    name=__host_metadata[1]
    return Encoding::UTF_8 if name=='UTF_8'
    return Encoding::US_ASCII if name=='US_ASCII'
    return Encoding::BINARY if name=='BINARY'
    raise ArgumentError, 'unsupported Regexp encoding'
  end
  def fixed_encoding?; __host_metadata[2]; end
  def casefold?; (@options & IGNORECASE) != 0; end

  def __search(string, pos = 0)
    return nil if string.__core_nil
    string = string.__core_symbol_text if string.__core_type(Symbol)
    raise TypeError, 'expected String' unless string.__core_type(String)
    raise TypeError, 'expected Integer position' unless pos.__core_type(Integer)
    pos += string.length if pos < 0
    return nil if pos < 0 || pos > string.length
    offset = string[0, pos].bytesize
    spans = Host.read('regexp://match/data', [@source, @options, string, offset])
    return nil unless spans
    MatchData.new(self, string, spans)
  end

  def match(string, pos = 0)
    result = __search(string, pos)
    __chiburu_backref_set(result)
    result && __core_block_given ? yield(result) : result
  end
  def match?(string, pos = 0)
    return false if string.__core_nil
    string = string.__core_symbol_text if string.__core_type(Symbol)
    raise TypeError, 'expected String' unless string.__core_type(String)
    raise TypeError, 'expected Integer position' unless pos.__core_type(Integer)
    pos += string.length if pos < 0
    return false if pos < 0 || pos > string.length
    offset = string[0, pos].bytesize
    Host.read('regexp://match', [@source, @options, string, pos])
  end
  def =~(string)
    result = __search(string, 0)
    __chiburu_backref_set(result)
    result ? result.begin(0) : nil
  end
  def ===(string)
    result = string.__core_type(String) ? __search(string, 0) : nil
    __chiburu_backref_set(result)
    !result.__core_nil
  end
  def self.last_match(index = nil)
    result = __chiburu_backref_get
    index.__core_nil || result.__core_nil ? result : result.__group(index)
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
    unless index.__core_type(Integer)
      if index.__core_type(String) || index.__core_type(Symbol)
        name=index.__core_type(Symbol) ? index.__core_symbol_text : index
        captures=@regexp.named_captures
        indices=captures[name]
        raise IndexError, "undefined group name reference: #{name}" unless indices
        position=indices.length-1
        while position>=0
          value=__group(indices[position])
          return value unless value.__core_nil
          position-=1
        end
        return nil
      end
      index = index.__to_int
    end
    if index < 0
      return nil if index < -(size - 1)
      index += size
    end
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
    regexp =~ self
  end
  def match(regexp, pos = 0)
    raise TypeError, 'wrong argument type (expected Regexp)' unless regexp.__core_type(Regexp)
    result = regexp.__search(self, pos)
    __chiburu_backref_set(result)
    result && __core_block_given ? yield(result) : result
  end
  def match?(regexp, pos = 0)
    raise TypeError, 'wrong argument type (expected Regexp)' unless regexp.__core_type(Regexp)
    regexp.match?(self, pos)
  end
end
