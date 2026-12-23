require 'rack'
Rack::Request

class QueryHostApp
  def call(env)
    return [200, {}, ['ignored']] unless env['PATH_INFO'] == '/query'
    request = Rack::Request.new(env)
    query = request.GET
    if env['REQUEST_METHOD'] == 'PATCH'
      query['title'] = 'changed'
      return [500, {}, ['lost identity']] unless request.GET.equal?(query)
    end
    title = request.GET['title']
    return [422, {}, ['invalid UTF-8']] if title.is_a?(String) && !title.valid_encoding?
    items = query['items']
    item = items.is_a?(Array) ? items[1] : nil
    name = item.is_a?(Hash) ? item['name'] : nil
    [200, {}, [title.is_a?(String) ? title : '-', '|', name.is_a?(String) ? name : '-']]
  rescue Rack::BadRequest => error
    [400, {}, [error.message]]
  end
end

Chiburu.run(QueryHostApp.new)
