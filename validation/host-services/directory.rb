# frozen_string_literal: true

class Directory
  def self.search(query)
    __wit_search(query)['results']
  end

  def self.messages(query)
    __wit_messages(query)
  end

  def call(env)
    query = env['PATH_INFO'].to_s
    people = Directory.search(query)
    labels = Directory.messages(query)
    if query == '/edit'
      labels[0]['en'] = 'changed'
      return [200, {}, [labels[0]['en'].to_s, ':', labels[1]['en'].to_s]]
    end
    [200, {}, [people[0]['name'].to_s, ':', people[1]['name'].to_s,
               ':', people[1]['active'].to_s, ':', people[1]['count'].to_s,
               ':', people[2]['name'].to_s, ':', people[2]['missing'].to_s,
               ':', labels[0]['en'].to_s, ':', labels[1]['en'].to_s]]
  rescue RuntimeError
    [502, {}, ['unavailable']]
  end
end

Chiburu.run Directory.new
