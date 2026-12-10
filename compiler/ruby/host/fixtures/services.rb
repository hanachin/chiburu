require_relative '../json'
require_relative '../regexp'
require_relative '../d1'
require_relative '../rack'
class ServicesApp
  def call(bytes)
    input=Host::JSON.parse(bytes)
    metadata=Host::Regexp.metadata_tuple('(?<word>a+)',0)
    match=Host::Regexp.search_spans('(a)(b)?',0,'za',0)
    fields=Host::Regexp.split_state(',',0,'a,b',0,0,0)
    rows=Host::D1.query('DB','select value from sample where id = ?', [input['id']])
    Host::JSON.generate({'match'=>match,'names'=>metadata[3], 'split'=>fields[0], 'rows'=>rows['rows'], 'env'=>Host::Rack.env})
  end
end
Chiburu.run(ServicesApp.new)
