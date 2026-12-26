# frozen_string_literal: true
require "chiburu/cloudflare"

class MutableRow
  def call(env)
    db = env["cloudflare.env"].DB
    row = db.prepare("SELECT title FROM items").first
    return [404, {}, ["missing"]] unless row
    other = row
    other["title"] = "updated".b
    [200, {}, [row["title"].encoding.name]]
  end
end

Chiburu.run(Cloudflare::Rack.new(MutableRow.new, d1: ["DB"]))
