# frozen_string_literal: true

require "sinatra/base"
require "json"

class ArticlesAPI < Sinatra::Base
  disable :logging, :sessions, :protection, :static, :dump_errors, :show_exceptions
  set :mustermann_opts, {uri_decode: false}

  COLLECTION = "/api/articles"
  DETAIL = "/api/articles/"
  SLUG = /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/

  get COLLECTION do
    list(env["cloudflare.env"].DB)
  end

  get "/api/articles/:slug" do
    slug = params["slug"]
    valid_slug?(slug) ? detail(env["cloudflare.env"].DB, slug) : json_error(404, "not_found")
  end

  post COLLECTION do
    create(env["cloudflare.env"].DB, request.body.read)
  end

  not_found { unmatched(env) }

  def unmatched(env)
    method = env["REQUEST_METHOD"]
    unless method == "GET" || method == "HEAD"
      path = env["PATH_INFO"]
      return json_error(405, "method_not_allowed", "GET, HEAD, POST") if path == COLLECTION

      if path.start_with?(DETAIL)
        slug = path.byteslice(DETAIL.bytesize, path.bytesize - DETAIL.bytesize)
        return json_error(405, "method_not_allowed", "GET, HEAD") if valid_slug?(slug)
      end
    end
    json_error(404, "not_found")
  end

  def list(db)
    rows = db.prepare("SELECT slug, title FROM posts ORDER BY id DESC LIMIT 20").all.rows
    json_response(200, rows)
  end

  def detail(db, slug)
    post = db.prepare("SELECT title, body FROM posts WHERE slug = ?").bind(slug).first
    return json_error(404, "not_found") unless post

    json_response(200, article(slug, post["title"].to_s, post["body"].to_s))
  end

  def create(db, input)
    begin
      data = JSON.parse(input)
    rescue JSON::ParserError
      return json_error(400, "invalid_json")
    end

    unless data.is_a?(Hash) && data.size == 3
      return json_error(422, "expected_article_fields")
    end

    slug = data["slug"]
    title = data["title"]
    body = data["body"]
    unless slug.is_a?(String) && title.is_a?(String) && body.is_a?(String) && valid_slug?(slug) &&
        title.bytesize <= 200 && !title.strip.empty? && body.bytesize <= 8000 && !body.strip.empty?
      return json_error(422, "expected_article_fields")
    end

    sql = "INSERT INTO posts (slug, title, body) VALUES (?, ?, ?) ON CONFLICT(slug) DO NOTHING"
    result = db.prepare(sql).bind(slug, title, body).run
    return json_error(409, "slug_already_exists") if result.changes == 0

    response["location"] = DETAIL + slug
    json_response(201, article(slug, title, body))
  end

  def valid_slug?(slug)
    slug.bytesize <= 80 && SLUG.match?(slug)
  end

  def article(slug, title, body)
    {"slug" => slug, "title" => title, "body" => body}
  end

  def json_response(code, value)
    status code
    content_type :json
    JSON.generate(value)
  end

  def json_error(status, code, allow = nil)
    response["allow"] = allow if allow
    json_response(status, {"error" => code})
  end
end
