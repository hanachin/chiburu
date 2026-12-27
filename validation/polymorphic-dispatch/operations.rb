# frozen_string_literal: true

require 'json'

class PolymorphicOperations
  def call(env)
    payload = JSON.parse(env['QUERY_STRING'])
    if env['PATH_INFO'] == '/display'
      return [200, {}, [payload.to_s]]
    end
    if env['PATH_INFO'] == '/snapshot' && payload.is_a?(Hash)
      before = payload.to_s
      payload.delete('name')
      return [200, {}, [before + '|' + payload.to_s]]
    end

    # The key and ensure must each run once, including on exceptional edges.
    @trace = ''
    begin
      value = payload[key]
      result = value.to_s
    rescue TypeError
      result = 'type'
    rescue NoMethodError
      result = 'missing'
    ensure
      @trace += '!'
    end
    [200, {}, [@trace + result]]
  end

  def key
    @trace += 'k'
    'name'
  end
end

Chiburu.run(PolymorphicOperations.new)
