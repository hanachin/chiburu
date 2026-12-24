# frozen_string_literal: true

require 'chiburu/cloudflare'
require_relative 'settings'

class Featured
  def call(env)
    slug = Settings.get('featured')
    return [404, {}, ['unset']] unless slug
    row = env['cloudflare.env'].DB.prepare('SELECT title FROM posts WHERE slug = ?').bind(slug).first
    return [404, {}, ['missing']] unless row

    [200, {}, [row['title'].to_s]]
  rescue RuntimeError
    [502, {}, ['unavailable']]
  end
end

Chiburu.run Cloudflare::Rack.new(Featured.new, d1: ['DB'])
