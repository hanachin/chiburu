# frozen_string_literal: true

# check_erb_views.rb places this entry alongside the blog helpers and views.
require "chiburu/cloudflare"
require "tilt"
require "tilt/erb"
require_relative "html_helpers"

class ErbD1App
  include BlogHTML

  # This fixture also runs against an untyped database. Only pass Ruby
  # strings to the blog helpers, including binary strings from D1 BLOBs.
  def valid_slug?(slug)
    slug.is_a?(String) && super(slug)
  end

  def escape_html(value)
    value.is_a?(String) ? super(value) : ""
  end

  def call(env)
    db = env["cloudflare.env"].DB
    if env["PATH_INFO"] == "/" || env["PATH_INFO"] == "/encoding"
      posts = db.prepare("SELECT slug, title FROM posts ORDER BY id DESC").all.rows
      if env["PATH_INFO"] == "/encoding"
        begin
          html = erb(:index, locals: {title: "Chiburu Blog", posts:})
          return [200, {}, [html.encoding.name]]
        rescue Encoding::CompatibilityError
          return [422, {}, ["incompatible"]]
        end
      end
      [200, {"content-type" => "text/html"}, [page(:index, locals: {title: "Chiburu Blog", posts:})]]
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
