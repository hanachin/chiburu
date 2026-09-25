class App < Chiburu::App
  def escape(value)
    value.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub('"', "&quot;")
  end

  def page(body)
    render "<!doctype html><meta charset=\"utf-8\"><title>Chiburu Articles</title><main><h1><a href=\"/articles\">Articles</a></h1>#{body}</main>"
  end

  get "/" do
    [302, {"location" => "/articles"}, []]
  end

  get "/articles" do
    rows = Host.read("d1://sql", {sql: "SELECT id, title, body, created_at, updated_at FROM articles ORDER BY id DESC"})
    items = rows.map { |row| "<li><a href=\"/articles/#{row["id"]}\">#{escape(row["title"])}</a></li>" }.join
    page "<p><a href=\"/articles/new\">New article</a></p><ul>#{items}</ul>"
  end

  get "/articles/new" do
    page '<form method="post" action="/articles"><p><input name="title" placeholder="Title" required></p><p><textarea name="body" placeholder="Body" required></textarea></p><button>Create</button></form>'
  end

  get "/articles/:id" do
    id = request.params["id"].to_i
    article = Host.read("d1://sql", {sql: "SELECT id, title, body, created_at, updated_at FROM articles WHERE id = ?", params: [id]}).first
    if article
      page "<article><h2>#{escape(article["title"])}</h2><p>#{escape(article["body"])}</p></article><p><a href=\"/articles/#{id}/edit\">Edit</a></p><form method=\"post\" action=\"/articles/#{id}/delete\"><button>Delete</button></form>"
    else
      render("Not Found", status: 404, content_type: "text/plain")
    end
  end

  post "/articles" do
    title = request.params["title"]
    body = request.params["body"]
    result = Host.write("d1://sql", {sql: "INSERT INTO articles(title, body) VALUES (?, ?)", params: [title, body]})
    [303, {"location" => "/articles/#{result["last_row_id"]}"}, []]
  end

  get "/articles/:id/edit" do
    id = request.params["id"].to_i
    article = Host.read("d1://sql", {sql: "SELECT id, title, body FROM articles WHERE id = ?", params: [id]}).first
    if article
      page "<form method=\"post\" action=\"/articles/#{id}\"><p><input name=\"title\" value=\"#{escape(article["title"])}\" required></p><p><textarea name=\"body\" required>#{escape(article["body"])}</textarea></p><button>Update</button></form>"
    else
      render("Not Found", status: 404, content_type: "text/plain")
    end
  end

  post "/articles/:id" do
    id = request.params["id"].to_i
    Host.write("d1://sql", {sql: "UPDATE articles SET title = ?, body = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", params: [request.params["title"], request.params["body"], id]})
    [303, {"location" => "/articles/#{id}"}, []]
  end

  post "/articles/:id/delete" do
    Host.delete("d1://sql", {sql: "DELETE FROM articles WHERE id = ?", params: [request.params["id"].to_i]})
    [303, {"location" => "/articles"}, []]
  end
end

app = App.new
Chiburu.focus
Chiburu.run(app)
