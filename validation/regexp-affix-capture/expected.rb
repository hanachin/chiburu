# frozen_string_literal: true

require "json"
require_relative "app"

app = RegexpAffixApp.new
paths = [
  ["/asset/_tok.png", "bytes"],
  ["/asset/%5f雪.aa%2e%70ng\n", "text"],
  ["/asset/_雪.png\n", "text"],
  ["/asset/%5F\xff.png\n".b, "bytes"],
  ["/asset/_test.png.png", "bytes"],
  ["/asset/_.png", "bytes"],
  ["/asset/_a/b.png", "bytes"],
  ["/asset/_a?b.png", "text"],
  ["/asset/%5fA%2e%70ng\n\n", "text"],
  ["/missing/_tok.png", "bytes"]
]
puts JSON.generate(paths.map do |path, encoding|
  status, _, body = app.call("PATH_INFO" => path, "HTTP_X_ENCODING" => encoding)
  [path.unpack1("H*"), encoding, status, body.join.b.unpack1("H*")]
end)
