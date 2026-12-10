require 'json'

formats = {'/local' => '%Y-%m-%d %H:%M:%S', '/iso' => '%Y-%m-%dT%H:%M:%S'}
vectors = [
  ['/health', 0, 0],
  ['/local', -1, -3600],
  ['/local', 951_868_799, 9 * 3600],
  ['/iso', 951_782_400, 0],
  ['/iso', -62_135_596_800, 0],
  ['/iso', 1_793_877_600, -(5 * 3600 + 30 * 60)],
]
puts JSON.generate(vectors.map do |path, seconds, offset|
  format = formats[path]
  body = format ? Time.at(seconds).getlocal(offset).strftime(format) : 'ready'
  {path: path, seconds: seconds.to_s, offset: offset, body: body}
end)
