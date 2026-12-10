require_relative 'generated/rack'
class Host::Rack
  def self.env
    result={}
    fields.each do |field|
      raise ArgumentError, 'duplicate Rack field' if result.key?(field['name'])
      result[field['name']]=field['value']
    end
    result
  end
end
