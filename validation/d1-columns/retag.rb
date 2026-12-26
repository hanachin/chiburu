# frozen_string_literal: true
require "chiburu/cloudflare"

class Retag
  def call(env)
    row = env["cloudflare.env"].DB.prepare("SELECT title FROM items").first
    return [404, {}, ["missing"]] unless row
    title = row["title"]
    title.force_encoding(Encoding::BINARY) if env["PATH_INFO"] == "/binary"
    [200, {}, [row["title"].encoding.name]]
  end
end

Chiburu.run(Cloudflare::Rack.new(Retag.new, d1: ["DB"]))
