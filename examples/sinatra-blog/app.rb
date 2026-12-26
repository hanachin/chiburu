# frozen_string_literal: true

require "sinatra/base"
require_relative "html_helpers"

class Blog < Sinatra::Base
  helpers BlogHelpers

  def plain_error(code, message)
    headers "content-type" => "text/plain"
    halt code, message
  end

  def db
    env["cloudflare.env"].DB
  end

  def valid_field?(text, max_bytes)
    text.bytesize <= max_bytes && text.valid_encoding? && !text.strip.empty?
  end

  before "/admin/*" do
    identity = env["cloudflare.identity"]
    @email = identity && identity["email"]
    plain_error 403, "Access required" unless @email.is_a?(String) && @email.valid_encoding?
  end

  get "/" do
    posts = case params["q"]
            in nil | ""
              db.prepare("SELECT slug, title FROM posts ORDER BY id DESC LIMIT 3").all.rows
            in String => query if query.valid_encoding?
              sql = "SELECT slug, title FROM posts WHERE instr(title, ?) > 0 OR instr(body, ?) > 0 ORDER BY id DESC LIMIT 3"
              db.prepare(sql).bind(query, query).all.rows
            else
              plain_error 422, "Invalid search query"
            end
    erb :index, locals: {title: "Chiburu Blog", posts:}
  end

  get "/articles/:slug" do
    slug = params["slug"]
    not_found unless valid_slug?(slug)

    post = db.prepare("SELECT title, body FROM posts WHERE slug = ?").bind(slug).first
    not_found unless post
    erb :post, locals: {title: post["title"], post:}
  end

  get "/admin/posts/new" do
    erb :new_post, locals: {title: "New post", email: @email}
  end

  post "/admin/posts" do
    unless (params in {slug: String => slug, title: String => title, body: String => body}) &&
           (path = article_path(slug)) &&
           valid_field?(title, 200) && valid_field?(body, 8000)
      plain_error 422, "Invalid slug, title or body"
    end

    sql = "INSERT INTO posts (slug, title, body) VALUES (?, ?, ?) ON CONFLICT(slug) DO NOTHING"
    inserted = db.prepare(sql).bind(slug, title, body).run
    plain_error 409, "Slug already exists" if inserted.changes == 0

    redirect path, 303
  end

  not_found do
    if request.get? || request.head?
      erb :not_found, locals: {title: "Post not found"}
    else
      headers "allow" => "GET, HEAD"
      status 405
    end
  end
end
