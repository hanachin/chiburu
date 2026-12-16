require "json"

class JSONSymbolKeysApp
  def call(env)
    input = env["QUERY_STRING"]
    if env["PATH_INFO"] == "/byte" || env["PATH_INFO"] == "/quote-byte"
      byte = input.byteslice(0, 1)
      return [200, {}, [byte]] if env["PATH_INFO"] == "/byte"

      return [200, {}, [JSON.generate([byte])]]
    end
    body = if env["PATH_INFO"] == "/symbols"
      symbol_keys(JSON.parse(input, symbolize_names: true))
    else
      string_keys(JSON.parse(input))
    end
    [200, {"content-type" => "application/json"}, [JSON.generate(body)]]
  rescue JSON::ParserError
    [400, {}, []]
  end

  def symbol_keys(data)
    return data unless data.is_a?(Hash)

    key = data.keys[0]
    nested = data[:items]
    entry = nested[0] if nested.is_a?(Array)
    {
      "symbol" => key.is_a?(Symbol),
      "same" => key == :id,
      "name" => key.is_a?(Symbol) ? key.to_s : nil,
      "lookup" => data[:id],
      "dynamic_lookup" => key.is_a?(Symbol) ? data[key] : nil,
      "missing_string" => !data.key?("id"),
      "nested" => entry.is_a?(Hash) ? entry[:"名前"] : nil,
      "empty" => data[:""],
      "roundtrip" => data
    }
  end

  def string_keys(data)
    return data unless data.is_a?(Hash)

    {"string" => data.keys[0].is_a?(String), "missing_symbol" => !data.key?(:id), "roundtrip" => data}
  end
end

Chiburu.run(JSONSymbolKeysApp.new)
