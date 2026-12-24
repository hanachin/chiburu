require "chiburu/cloudflare"

class CloudflareD1App
  SELECT_NOTE = "SELECT id, title FROM notes WHERE id = ?"
  SELECT_ALL = "SELECT id, title FROM notes ORDER BY id"
  INSERT_NOTE = "INSERT INTO notes (title) VALUES (?)"

  class Note
    attr_reader :id, :title

    def initialize(row)
      @id = row["id"]
      @title = row["title"]
    end

    def rename(title)
      @title = title
    end
  end

  def call(env)
    db = env["cloudflare.env"].DB
    value = env["QUERY_STRING"].to_s
    case env["PATH_INFO"]
    when "/planned"
      db.prepare(SELECT_NOTE).bind(value)
      [204, {}, []]
    when "/encodings"
      row = db.prepare("SELECT '沖縄' AS content, X'FF' AS raw").first
      return [404, {}, []] unless row
      text, raw = row["content"], row["raw"]
      return [422, {}, []] unless text.is_a?(String) && raw.is_a?(String)
      [200, {}, [text.encoding.name, ":", raw.encoding.name, ":", raw.valid_encoding?.to_s]]
    when "/first"
      row = db.prepare(SELECT_NOTE).bind(value).first
      if row.nil?
        [404, {}, ["missing"]]
      else
        [200, {}, [row["title"].to_s, ":", row["id"].to_s]]
      end
    when "/copy"
      original = {"seed" => "kept"}
      value.split(",").each { |key| original[key] = "shared" }
      copy = original.dup
      alias_of_copy = copy
      row = db.prepare(SELECT_NOTE).bind(value).first
      if row.nil?
        [404, {}, ["missing"]]
      else
        alias_of_copy.merge!(row)
        [200, {}, [copy["id"].to_s, ":", copy["title"].to_s, ":",
                   original["id"].nil?.to_s, ":", copy["seed"]]]
      end
    when "/reuse"
      sql = SELECT_NOTE.dup
      prepared = db.prepare(sql)
      sql.replace("invalid SQL")
      param = value.dup
      left = prepared.bind(param)
      param.replace("2")
      right = prepared.bind(param)
      a = left.first
      b = right.first
      if a.nil? || b.nil?
        [404, {}, ["missing"]]
      else
        [200, {}, [a["title"].to_s, "|", b["title"].to_s]]
      end
    when "/write"
      result = db.prepare(INSERT_NOTE).bind(env["rack.input"].read.to_s).run
      [201, {}, [result.changes.to_s, ":", result.last_row_id.to_s]]
    when "/list"
      rows = db.prepare(SELECT_ALL).all.rows
      [200, {}, [rows.map { |row| row["title"].to_s }.join("|")]]
    when "/models"
      notes = db.prepare(SELECT_ALL).all.rows.map { |row| Note.new(row) }
      notes.each { |note| @selected = note if note.id.to_s == value }
      @selected.rename("selected") if @selected
      [200, {}, [notes.map { |note| note.title.to_s }.join("|")]]
    when "/error"
      begin
        db.prepare("not valid SQL").run
        [500, {}, ["unexpected success"]]
      rescue RuntimeError
        [502, {}, ["database error"]]
      end
    else
      [404, {}, ["unknown"]]
    end
  end
end

Chiburu.run Cloudflare::Rack.new(CloudflareD1App.new, d1: ["DB"])
