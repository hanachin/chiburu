# frozen_string_literal: true
require "chiburu/cloudflare"

class Columns
  def call(env)
    db = env["cloudflare.env"].DB
    if env["PATH_INFO"] == "/list"
      result = +""
      db.prepare("SELECT title FROM items").all.rows.each do |row|
        result << row["title"]
      end
      [200, {}, [result.encoding.name, ":", result]]
    else
      item = db.prepare("SELECT id, title AS label, data, note FROM items WHERE id = ?").bind(1).first
      return [404, {}, ["missing"]] unless item
      bytes = item["data"]
      [200, {}, [item["id"].to_s, ":", item["label"].encoding.name, ":",
                 bytes ? bytes.encoding.name : "nil", ":", item["note"] || "nil"]]
    end
  end
end

Chiburu.run(Cloudflare::Rack.new(Columns.new, d1: ["DB"]))
