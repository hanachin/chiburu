require 'minitest/autorun'
require_relative '../lib/chiburu/routes'
require_relative '../runtime/routes'

class RoutesTest < Minitest::Test
  def test_manifest_and_real_blocks
    root = File.expand_path('..', __dir__)
    source = File.read(File.join(root, 'tests/routes-app.rb'))
    manifest = Chiburu::Routes.manifest(source, runtime: File.join(root, 'runtime/routes.rb'), directory: root)
    assert_equal %w[GET GET POST DELETE], manifest['routes'].map { |row| row['method'] }
    klass = Class.new(Chiburu::App)
    captured = 'captured'
    klass.get('/x') { [200, {}, [captured, request.params['id'], self.class == klass, request.equal?(request)]] }
    app = klass.new
    assert_equal [captured, '42', true, true], app.call({'REQUEST_METHOD'=>'GET', 'chiburu.route_pattern'=>'/x', 'chiburu.params'=>{'id'=>'42'}})[2]
    assert_equal [captured, '43', true, true], app.call({'REQUEST_METHOD'=>'GET', 'chiburu.route_pattern'=>'/x', 'chiburu.params'=>{'id'=>'43'}})[2]
    assert_equal 404, app.call({'REQUEST_METHOD'=>'GET'})[0]
    assert_raises(ArgumentError) { klass.get('/x') {} }
  end
end
