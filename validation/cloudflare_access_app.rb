require "chiburu/cloudflare"
require "chiburu/cloudflare/access"

class CloudflareAccessApp
  def call(env)
    identity = env["cloudflare.identity"]
    path = env["PATH_INFO"]
    return [200, {}, ["public"]] unless path == "/admin/posts/new" || path == "/admin/posts"
    return [403, {}, []] unless identity

    email = identity["email"]
    return [403, {}, []] unless email.is_a?(String)
    if path == "/admin/posts/new"
      name = identity["name"]
      groups = identity["groups"]
      uid = identity["uid"]
      return [422, {}, []] unless name.is_a?(String) && groups.is_a?(Array) && uid.is_a?(Integer)
      group = groups[0]
      return [422, {}, []] unless group.is_a?(Hash)
      label = group["name"]
      return [422, {}, []] unless label.is_a?(String)

      return [200, {}, [email, "|", name, "|", label, "|", uid.to_s]]
    end

    data = env["rack.input"].read.to_s
    env["cloudflare.env"].DB.prepare("INSERT INTO posts (email, form) VALUES (?, ?)").bind(email, data).run
    [303, {"location" => "/"}, []]
  end
end

app = Cloudflare::Access.new(CloudflareAccessApp.new)
Chiburu.run Cloudflare::Rack.new(app, d1: ["DB"])
