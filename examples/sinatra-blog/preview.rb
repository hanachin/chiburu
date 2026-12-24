# frozen_string_literal: true

require "tilt"
require "tilt/erb"
require_relative "html_helpers"

# Read-only preview of the blog's ERB files, using an in-memory post.
class BlogPreview
  include BlogHTML

  def call(env)
    path = env["PATH_INFO"]
    # Rack headers can be binary. Validate a UTF-8 copy before rendering.
    text = (env["HTTP_X_PREVIEW_TEXT"] || "沖縄 & Ruby").dup.force_encoding(Encoding::UTF_8)
    return [422, {"content-type" => "text/plain"}, ["Invalid preview text"]] unless text.valid_encoding?
    post = {"title" => text, "slug" => "one", "body" => text}
    html = case path
           when "/"
             page :index, locals: {title: "Chiburu Blog", posts: [post]}
           when "/empty"
             page :index, locals: {title: "Chiburu Blog", posts: []}
           when "/articles/one"
             page :post, locals: {title: text, post: post}
           when "/admin/posts/new"
             page :new_post, locals: {title: "New post", email: text}
           else
             return [404, {"content-type" => "text/html"}, [page(:not_found, locals: {title: "Post not found"})]]
           end
    [200, {"content-type" => "text/html"}, [html]]
  end
end

Chiburu.run(BlogPreview.new)
