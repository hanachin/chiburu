require_relative 'generated/regexp'
class Host::Regexp
  def self.metadata_tuple(source,options)
    info=metadata(source,options); captures={}
    info['captures'].each{|entry|captures[entry['name']]=entry['indices']}
    [info['options'],info['encoding'],info['fixed'],info['names'],captures]
  end
  def self.search_spans(source,options,input,byte_offset)
    spans=search(source,options,input,byte_offset)
    return nil unless spans
    spans.map{|span|span ? [span['start'],span['end']] : nil}
  end
  def self.split_state(source,options,input,limit,source_encoding,input_encoding)
    state=split(source,options,input,limit,source_encoding,input_encoding)
    spans=state['last-match']
    [state['fields'],spans && spans.map{|span|span ? [span['start'],span['end']] : nil}]
  end
end
