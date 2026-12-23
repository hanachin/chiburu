# frozen_string_literal: true

require "sinatra/base"
require "json"

# Sinatra asks Rack for form parameters before dispatch. This API only
# accepts JSON, so reserve the input stream for the route that consumes it.
class ArticleInput
  def initialize(app)
    @app = app
  end

  def call(env)
    env["articles.input"] = env.delete("rack.input")
    @app.call(env)
  end
end

class ArticlesAPI < Sinatra::Base
  disable :logging, :sessions, :protection, :static, :dump_errors, :show_exceptions
  set :mustermann_opts, {uri_decode: false}

  COLLECTION = "/api/articles"
  DETAIL = "/api/articles/"
  DETAIL_ROUTE = Mustermann.new(DETAIL + ":slug", uri_decode: false)
  SLUG = /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/

  get COLLECTION do
    list(env["cloudflare.env"].DB)
  end

  get DETAIL_ROUTE do
    slug = params["slug"]
    valid_slug?(slug) ? detail(env["cloudflare.env"].DB, slug) : json_error(404, "not_found")
  end

  post COLLECTION do
    if json_request?(env)
      create(env["cloudflare.env"].DB, env["articles.input"].read)
    else
      json_error(415, "expected_application_json")
    end
  end

  not_found { unmatched(env) }

  def json_request?(env)
    type = env["CONTENT_TYPE"].to_s.b.force_encoding(Encoding::UTF_8)
    /\Aapplication\/json[ \t]*(?:;|\z)/i.match?(type)
  end

  def unmatched(env)
    method = env["REQUEST_METHOD"]
    unless method == "GET" || method == "HEAD"
      path = env["PATH_INFO"]
      return json_error(405, "method_not_allowed", "GET, HEAD, POST") if path == COLLECTION

      values = DETAIL_ROUTE.params(path)
      return json_error(405, "method_not_allowed", "GET, HEAD") if values && valid_slug?(values["slug"])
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
    slug.bytesize <= 80 && slug.ascii_only? && SLUG.match?(slug)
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
