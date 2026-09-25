# Included only when the application's Regexp construction is not all literal.
class Regexp
  def initialize(source, options = 0, registered_id = nil)
    raise TypeError, 'expected String' unless source.is_a?(String)
    raise TypeError, 'expected Integer options' unless options.is_a?(Integer)
    raise ArgumentError, 'unsupported Regexp options' if options < 0 || options > 7
    @id = registered_id.nil? ? Host.read('regexp://pattern', [source, options]) : registered_id
    @source = source.dup.freeze
    @options = options
  end
end
