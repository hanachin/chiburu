# Run with the Sinatra blog's Gemfile to exercise the actual Rack routes.
require "rack"
require "rack/mock"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
entry = File.expand_path("../examples/sinatra-blog/config.ru", __dir__)
client = Rack::MockRequest.new(Rack::Builder.parse_file(entry))

class Cloudflare::D1
  POSTS = {}

  def self.execute(database, sql, params, action)
    raise database unless database == "DB"

    rows, changes = case [action, sql]
    when ["run", "INSERT INTO posts (slug, title, body) VALUES (?, ?, ?) ON CONFLICT(slug) DO NOTHING"]
      slug, title, body = params.map { |param| param.fetch("text") }
      if POSTS.key?(slug)
        [[], 0]
      else
        POSTS[slug] = {"slug" => slug, "title" => title, "body" => body}
        [[], 1]
      end
    when ["first", "SELECT title, body FROM posts WHERE slug = ?"]
      post = POSTS[params.first.fetch("text")]
      [post ? [post] : [], 0]
    when ["run", "SELECT slug, title FROM posts WHERE instr(title, ?) > 0 OR instr(body, ?) > 0 ORDER BY id DESC LIMIT 3"]
      title_query, body_query = params.map { |param| param.fetch("text") }
      [POSTS.values.reverse.select { |post| post["title"].include?(title_query) || post["body"].include?(body_query) }.first(3), 0]
    when ["run", "SELECT slug, title FROM posts ORDER BY id DESC LIMIT 3"]
      [POSTS.values.reverse.first(3), 0]
    else
      raise "unexpected query #{action} #{sql}"
    end
    {"rows" => rows, "changes" => changes, "last-row-id" => nil}
  end
end

if ARGV == ["--local-d1"]
  require "json"
  service = IO.popen([ENV.fetch("NODE", "node"), File.join(__dir__, "local_blog_d1.mjs")], "r+")
  service.sync = true
  Cloudflare::D1.define_singleton_method(:execute) do |database, sql, params, action|
    service.puts JSON.generate(database:, sql:, params:, action:)
    JSON.parse(service.readline)
  end
  at_exit { service.close }
end

def expect(response, status, text = nil)
  raise "expected #{status}, got #{response.status}: #{response.body}" unless response.status == status
  body = response.body.dup.force_encoding(Encoding::UTF_8)
  raise "missing #{text.inspect} in #{body}" if text && (!body.valid_encoding? || !body.include?(text))
end

trusted = {"chiburu.access_identity" => {"email" => "editor@example.com"}}
form = {"CONTENT_TYPE" => "application/x-www-form-urlencoded", input: "slug=hello&title=%E6%B2%96%E7%B8%84+%26+Ruby&body=A%2BB"}
expect(client.get("/admin/posts/new"), 403, "Access required")
expect(client.get("/%61dmin/posts/new"), 403, "Access required")
expect(client.post("/admin%2Fposts", form), 403, "Access required")
expect(client.post("/admin/posts", form.merge("cloudflare.identity" => Object.new)), 403, "Access required")
expect(client.get("/admin/missing"), 403, "Access required")
expect(client.get("/admin/missing", trusted), 404)
expect(client.get("/admin/"), 403, "Access required")
expect(client.get("/administrator/missing"), 404)
expect(client.get("/admin/posts/new", trusted), 200, "editor@example.com")
editor = {"chiburu.access_identity" => {"email" => %q{a<"'&>b@example.com}}}
expect(client.get("/admin/posts/new", editor), 200, "<p>a&lt;&quot;&#39;&amp;&gt;b@example.com</p>")
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad%2Furl&title=T&body=B")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=%FF&body=B")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=&body=B")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=T")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title[]=T&body=B")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=T&body[text]=B")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug[]=bad&title=T&body=B")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=T&body=+++")), 422)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=%ZZ&body=B")), 400)
expect(client.post("/admin/posts", trusted.merge(form).merge(input: "slug=bad&title=T&title[]=U&body=B")), 400)
database = Cloudflare::D1.new("DB")
lookup = database.prepare("SELECT title, body FROM posts WHERE slug = ?")
%w[hello bad bad/url].each do |slug|
  raise "rejected request wrote #{slug}" if lookup.bind(slug).first
end

created = client.post("/admin/posts", trusted.merge(form))
expect(created, 303)
raise created["location"].inspect unless created["location"] == "http://example.org/articles/hello"
expect(client.post("/admin/posts", trusted.merge(form)), 409)
expect(client.get("/"), 200, "沖縄 &amp; Ruby")
article = client.get("/articles/hello")
expect(article, 200, "A+B")
raise "missing frame protection" unless article["x-frame-options"] == "SAMEORIGIN"
raise "missing content-type protection" unless article["x-content-type-options"] == "nosniff"
head = client.head("/articles/hello")
expect(head, 200)
raise "HEAD must keep the GET length without the body" unless head.body.empty? && head["content-length"] == article.body.bytesize.to_s
expect(client.get("/articles/missing"), 404)
escaped_post = Rack::Utils.build_query(slug: "escaped", title: %q{<沖縄 & "Ruby">}, body: "<script>alert(1)</script>")
expect(client.post("/admin/posts", trusted.merge(form).merge(input: escaped_post)), 303)
escaped = client.get("/articles/escaped")
expect(escaped, 200, "<title>&lt;沖縄 &amp; &quot;Ruby&quot;&gt;</title>")
expect(escaped, 200, "<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>")
import = database.prepare("INSERT INTO posts (slug, title, body) VALUES (?, ?, ?) ON CONFLICT(slug) DO NOTHING")
%w[hello?draft hello#part].each do |slug|
  input = Rack::Utils.build_query(slug: slug, title: "draft", body: "text")
  expect(client.post("/admin/posts", trusted.merge(form).merge(input: input)), 422)
  import.bind(slug, 'draft <"title"> &amp;', "imported").run
end
imported = client.get("/?q=imported")
expect(imported, 200)
raise "invalid imported link" unless imported.body.scan("<li>draft &lt;&quot;title&quot;&gt; &amp;amp;</li>").length == 2
expect(client.get("/articles/hello%3Fdraft"), 404)
expect(client.get("/articles/hello%23part"), 404)
raise escaped["content-type"].inspect unless escaped.media_type == "text/html"
expect(client.get("/articles/%68ello"), 200, "A+B")
expect(client.get("/%61rticles/hello"), 200, "A+B")
expect(client.get("/articles%2Fhello"), 200, "A+B")
expect(client.get("/articles/hello/extra"), 404)
expect(client.get("/posts/hello"), 404)
duplicate = client.post("/admin/posts?title=query", trusted.merge(form).merge(input: "slug=repeat&title=first&title=last&body=from+Rack"))
expect(duplicate, 303)
raise "Rack form precedence" unless lookup.bind("repeat").first.values_at("title", "body") == ["last", "from Rack"]
found = client.get("/", "QUERY_STRING" => "q=%E6%B2%96%E7%B8%84")
expect(found, 200, "/articles/hello")
raise "search returned unrelated article" if found.body.include?("/articles/repeat")
expect(client.get("/?q=first&q=last"), 200, "/articles/repeat")
expect(client.get("/?q="), 200, "/articles/repeat")
expect(client.get("/", "QUERY_STRING" => "q=%ZZ"), 400)
expect(client.get("/", "QUERY_STRING" => "q=%FF"), 422)
expect(client.get("/", "QUERY_STRING" => "q[]=one"), 422)
expect(client.get("/", "QUERY_STRING" => "q[text]=one"), 422)
expect(client.get("/", "QUERY_STRING" => "q=x&q[]=y"), 400)
fallback = client.post("/admin/posts?body=Ruby%2BD1", trusted.merge(form).merge(input: "slug=query-body&title=%3D%26&tags[][name]=Ruby&tags[][name]=Rack"))
expect(fallback, 303)
raise "query fallback or percent decoding" unless lookup.bind("query-body").first.values_at("title", "body") == ["=&", "Ruby+D1"]

limits = {slug: "limits", title: "あ" * 66 + "AB", body: "b" * 8000}
[[limits.merge(title: "あ" * 67), 422], [limits.merge(body: "b" * 8001), 422], [limits, 303]].each do |fields, status|
  input = Rack::Utils.build_query(fields)
  expect(client.post("/admin/posts", trusted.merge(form).merge(input:)), status)
end

target = "http://example.org:8080"
posted = client.post("#{target}/admin/posts", trusted.merge(form).merge(input: "slug=port-test&title=T&body=B"))
expect(posted, 303)
raise posted["location"].inspect unless posted["location"] == "#{target}/articles/port-test"

# An invalid slug must never reach D1. An invalid database argument on a
# valid lookup is an application error, even if it raises ArgumentError.
Cloudflare::D1.define_singleton_method(:execute) { |*| raise ArgumentError, "invalid database argument" }
expect(client.get("/articles/hello%3Fdraft"), 404)
expect(client.get("/articles/hello"), 500)
puts "Sinatra routes and Rack parameter checks passed"
