# frozen_string_literal: true

require 'rack'
require 'rack/request'
require 'rack/utils'

class FormApp
  def text(value)
    value.is_a?(String) ? value : ''
  end

  def call(env)
    params = Rack::Request.new(env).params
    post = params['post']
    body = post.is_a?(Hash) ? post['body'] : nil
    items = params['items']
    item = items.is_a?(Array) ? items[1] : nil
    name = item.is_a?(Hash) ? item['name'] : nil
    [200, {}, [text(params['q']), '|', text(body), '|', text(name)]]
  rescue Rack::QueryParser::ParameterTypeError, Rack::QueryParser::InvalidParameterError
    [400, {}, ['Invalid parameters']]
  end
end

Chiburu.run FormApp.new
