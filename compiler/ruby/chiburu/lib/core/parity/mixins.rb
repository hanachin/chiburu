# Standard mixins; defined after public core methods.
class Array
  include Enumerable
end
class Hash
  include Enumerable
end
class Range
  include Enumerable
end
class Enumerator
  include Enumerable
end
class String
  include Comparable
end
class Symbol
  def self.all_symbols; __core_all_symbols; end
  include Comparable
  def succ; __core_symbol_text.__core_ruby_string_succ.__core_string_intern; end
  alias next succ
  def length; __core_symbol_text.__core_string_length; end
  alias size length
  def empty?; __core_symbol_text.__core_string_length == 0; end
  def upcase(*options); __core_symbol_text.__core_ruby_string_case(1,options).__core_string_intern; end
  def downcase(*options); __core_symbol_text.__core_ruby_string_case(0,options).__core_string_intern; end
  def capitalize(*options); __core_symbol_text.__core_ruby_string_case(2,options).__core_string_intern; end
  def swapcase(*options); __core_symbol_text.__core_ruby_string_case(3,options).__core_string_intern; end
  def casecmp(other)
    return nil unless other.__core_type(Symbol)
    __core_symbol_text.__core_string_unicode_case(5) <=> other.__core_symbol_text.__core_string_unicode_case(5)
  end
  def casecmp?(other)
    return nil unless other.__core_type(Symbol)
    __core_symbol_text.__core_string_unicode_case(4) == other.__core_symbol_text.__core_string_unicode_case(4)
  end
  def match?(pattern, position=0)
    __core_symbol_text.match?(pattern, position)
  end
end
