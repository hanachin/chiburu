require_relative '../../../compiler/ruby/host/generated/json'

class Host::JSON
  def self.parse(text, symbolize_names = false)
    return __wit_parse_symbolized_value(text) if symbolize_names
    __wit_parse_value(text)
  end

  def self.generate(value)
    __wit_generate_value(value)
  end
end
