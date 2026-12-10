require_relative 'generated/d1'
class Host::D1
  class Blob
    attr_reader :bytes
    def initialize(bytes); @bytes=bytes; end
  end
  def self.encode_value(value)
    if value.nil?; kind=0; text=''; bytes=''
    elsif value.is_a?(Integer); kind=1; text=value.to_s; bytes=''
    elsif value.is_a?(Float); kind=2; text=value.to_s; bytes=''
    elsif value.is_a?(String); kind=3; text=value; bytes=''
    elsif value.is_a?(Blob); kind=4; text=''; bytes=value.bytes
    else; raise TypeError, 'unsupported D1 value'
    end
    {'kind'=>kind,'text'=>text,'bytes'=>bytes}
  end
  def self.decode_value(value)
    case value['kind']
    when 0; nil
    when 1; value['text'].to_i
    when 2; value['text'].to_f
    when 3; value['text']
    when 4; value['bytes']
    else; raise ArgumentError, 'D1 value kind'
    end
  end
  def self.query(database,sql,params=[])
    result=query_values(database,sql,params.map{|value|encode_value(value)})
    rows=result['rows'].map do |row|
      fields={}
      row['columns'].each do |column|
        raise ArgumentError, 'duplicate D1 column' if fields.key?(column['name'])
        fields[column['name']]=decode_value(column['value'])
      end
      fields
    end
    {'rows'=>rows,'changes'=>result['changes'],'last_row_id'=>result['last-row-id']}
  end
end
