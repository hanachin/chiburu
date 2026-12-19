require 'rack'
require 'rack/query_parser'

# The real Ruby method lookup still wins when the producer is replaced.
class FixedFields < Rack::QueryParser
  def each_query_pair(input, separator)
    yield 'key', 'fixed'
  end
end

# A different owner and selector exercise ordinary dispatch. Only the
# inherited wire producer is shared with Rack's own callers.
class Fields < Rack::QueryParser
  alias each_field each_query_pair

  def flat(input)
    value = parse_query(input)['a']
    value.is_a?(Array) ? value.join('|') : (value || '-')
  end

  def keys(input)
    names = []
    each_field(input, '&') { |key| names << key }
    names.join('|')
  end

  def ordered(input)
    result = []
    each_field(input, nil) do |k, v|
      result << [k, v]
    end
    result
  end

  def reversed(input)
    result = []
    each_field(input, nil) do |key, value|
      result << [value, key]
    end
    result
  end

  def selected(input)
    names = []
    each_field(input, '&') do |key, value|
      break if key == 'stop'
      next if key == 'skip'
      names << key
    end
    names.join('|')
  end

  def rescued(input)
    result = []
    begin
      each_field(input, '&') { |k, v| result << [k, v] }
    rescue Rack::QueryParser::InvalidParameterError
      pair = result[0]
      return pair ? pair[0] : 'empty'
    end
    'ok'
  end

  def rescued_keys(input)
    names = []
    begin
      each_field(input, '&') { |key| names << key }
    rescue Rack::QueryParser::InvalidParameterError
      return names.join('|')
    end
    'ok'
  end

  def check(input)
    each_field(input, '&') do |name, value|
      raise ArgumentError, 'bad field' if name == 'bad'
      return 'done' if name == 'done'
    end
    'ok'
  end

  def call(env)
    input = env['QUERY_STRING'].to_s
    path = env['PATH_INFO']
    if path == '/flat'
      body = flat(input)
    elsif path == '/override'
      fixed = FixedFields.new(Rack::QueryParser::Params, 32)
      body = fixed.parse_query_pairs(input)[0][1]
    elsif path == '/keys'
      body = keys(input)
    elsif path == '/select'
      body = selected(input)
    elsif path == '/rescue-keys'
      body = rescued_keys(input)
    elsif path == '/rescue'
      body = rescued(input)
    elsif path == '/check'
      body = check(input)
    else
      rows = path == '/reversed' ? reversed(input) : ordered(input)
      pair = rows[1]
      body = pair ? (pair[1] || 'nil') : 'none'
    end
    [200, {}, [body]]
  rescue Rack::QueryParser::InvalidParameterError => e
    [400, {}, [e.message]]
  rescue Rack::QueryParser::QueryLimitError => e
    [413, {}, [e.message]]
  end
end

Chiburu.run Fields.new(Rack::QueryParser::Params, 32, params_limit: 8)
