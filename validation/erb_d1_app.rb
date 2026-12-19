# frozen_string_literal: true

# check_erb_views.rb places this entry alongside the blog helpers and views.
require "chiburu/cloudflare"
require "tilt"
require "tilt/erb"
require_relative "html_helpers"

class ErbD1App
  include BlogHTML

  def call(env)
    db = env["cloudflare.env"].DB
    if env["PATH_INFO"] == "/"
      posts = db.prepare("SELECT slug, title FROM posts ORDER BY id DESC LIMIT 3").all.rows
      [200, {"content-type" => "text/html"}, [page(:index, locals: {title: "Chiburu Blog", posts: posts})]]
    else
      post = db.prepare("SELECT title, body FROM posts WHERE slug = ?").bind(env["QUERY_STRING"].to_s).first
      if post
        [200, {"content-type" => "text/html"}, [page(:post, locals: {title: post["title"], post: post})]]
      else
        [404, {"content-type" => "text/html"}, [page(:not_found, locals: {title: "Post not found"})]]
      end
    end
  end
end

Chiburu.run(Cloudflare::Rack.new(ErbD1App.new, d1: ["DB"]))
