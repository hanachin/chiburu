# frozen_string_literal: true

require "sinatra/base"
require "tilt/erb"
require_relative "html_helpers"

class Blog < Sinatra::Base
  set :views, File.expand_path("views", __dir__)
  disable :logging, :sessions, :protection, :static, :dump_errors, :show_exceptions
  set :mustermann_opts, {uri_decode: false}

  include BlogPostLinks

  before "/admin/*" do
    halt 403, {"content-type" => "text/plain"}, ["Access required"] unless env["cloudflare.identity"]
  end

  def escape_html(value)
    return "" unless value.is_a?(String)

    # The HTML response and the stored post fields use UTF-8.
    Rack::Utils.escape_html(value.b.force_encoding(Encoding::UTF_8))
  end

  get "/" do
    index(env)
  end

  get "/articles/:slug" do
    article(env, params["slug"])
  end

  get "/admin/posts/new" do
    new_post(env)
  end

  post "/admin/posts" do
    publish(env)
  end

  not_found { unmatched(env) }

  def html(text, code = 200)
    [code, {"content-type" => "text/html;charset=utf-8"}, [text]]
  end

  def index(env)
    query = params["q"]
    return [422, {"content-type" => "text/plain"}, ["Invalid search query"]] unless query.nil? || query.is_a?(String) && query.valid_encoding?
    db = env["cloudflare.env"].DB
    posts = if query.nil? || query.empty?
              db.prepare("SELECT slug, title FROM posts ORDER BY id DESC LIMIT 3").all.rows
            else
              db.prepare("SELECT slug, title FROM posts WHERE instr(title, ?) > 0 OR instr(body, ?) > 0 ORDER BY id DESC LIMIT 3").bind(query, query).all.rows
            end
    html(erb(:index, locals: {title: "Chiburu Blog", posts: posts}))
  end

  def article(env, slug)
    return missing unless slug.valid_encoding?
    sql = "SELECT title, body FROM posts WHERE slug = ?"
    post = env["cloudflare.env"].DB.prepare(sql).bind(slug).first
    post ? html(erb(:post, locals: {title: post["title"], post: post})) : missing
  rescue ArgumentError
    missing
  end

  def unmatched(env)
    method = env["REQUEST_METHOD"]
    method == "GET" || method == "HEAD" ? missing : [405, {"allow" => "GET, HEAD"}, []]
  end

  def missing
    html(erb(:not_found, locals: {title: "Post not found"}), 404)
  end

  def new_post(env)
    identity = env["cloudflare.identity"]
    email = identity["email"]
    halt 403, {"content-type" => "text/plain"}, ["Access required"] unless email.is_a?(String)

    html(erb(:new_post, locals: {title: "New post", email: email}))
  end

  def valid_field?(value, max_bytes)
    value.is_a?(String) && value.valid_encoding? && value.bytesize <= max_bytes && !value.strip.empty?
  end

  def publish(env)
    slug, title, body = params["slug"], params["title"], params["body"]
    unless valid_field?(slug, 80) && /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/.match?(slug) &&
        valid_field?(title, 200) && valid_field?(body, 8000)
      return [422, {"content-type" => "text/plain"}, ["Invalid slug, title or body"]]
    end
    sql = "INSERT INTO posts (slug, title, body) VALUES (?, ?, ?) ON CONFLICT(slug) DO NOTHING"
    inserted = env["cloudflare.env"].DB.prepare(sql).bind(slug, title, body).run
    if inserted.changes == 0
      [409, {"content-type" => "text/plain"}, ["Slug already exists"]]
    else
      [303, {"location" => "/articles/#{slug}"}, []]
    end
  end
end
