# Run the complete RITE -> build-time JS -> Chiburu MatchData path.
ENV['CHIBURU_MAX_ENVS'] ||= '256'
ENV['CHIBURU_MAX_IVARS'] ||= '512'
ENV['CHIBURU_MAX_OBJECTS'] ||= '63'
ENV['CHIBURU_STACK_BYTES'] ||= '262144'
ENV['CHIBURU_MAX_ARRAYS'] ||= '256'
ENV['CHIBURU_ARRAY_ELEMS'] ||= '2048'
require_relative '../../lib/chiburu/tasks'
require_relative '../../lib/chiburu/static_regexp'
root = File.expand_path('../..', __dir__)
dir = File.join(root, '.build/static-regexp')
FileUtils.mkdir_p(dir)
reference = File.join(root, 'tests/reference/mruby-regexp-4.1.0-rc2/match_data.rb')
label = 'MatchData captures across alternation branches'
upstream = Prism.parse_file(reference).value.statements.body.find do |node|
  node.is_a?(Prism::CallNode) && node.name == :assert && node.arguments.arguments.first.unescaped == label
end
raise 'upstream test not found' unless upstream
fixture = File.join(dir, 'fixture.rb')
harness = <<~RUBY
  def assert(name); yield; end
  def assert_equal(expected, actual); raise 'assert_equal' unless expected == actual; end
  def assert_nil(actual); raise 'assert_nil' unless actual.nil?; end
RUBY
scope_reference = File.join(root, 'tests/reference/mruby-regexp-4.1.0-rc2/backref_scope.rb')
scope_nodes = Prism.parse_file(scope_reference).value.statements.body
scope_helpers = scope_nodes.select { |node| node.is_a?(Prism::DefNode) && %i[backref_scope_match backref_scope_no_match backref_scope_reads backref_scope_own].include?(node.name) }
scope_tests = scope_nodes.select { |node| node.is_a?(Prism::CallNode) && node.name == :assert }.first(4)
File.write(fixture, harness + scope_helpers.map { |node| node.location.slice }.join("\n") + "\n" +
  upstream.location.slice + "\n" + scope_tests.map { |node| node.location.slice }.join("\n") + "\n" +
  File.read(File.join(root, 'tests/regexp/static.rb')) + "\n" + File.read(File.join(root, 'tests/regexp/scopes.rb')))

input = File.join(dir, 'input.mrb')
abort unless system(ENV.fetch('MRBC'), '-o', input, fixture)
entries = Chiburu::StaticRegexp.compile(File.binread(input))
File.write(File.join(dir, 'regexp.mjs'), "export default #{JSON.generate(entries)};\n")
File.write(File.join(dir, 'regexp.rb'), Chiburu::StaticRegexp.ruby_source(entries, required: Chiburu::StaticRegexp.required?(File.binread(input))))
combined = File.join(dir, 'combined.rb')
File.write(combined, File.read(File.join(dir, 'regexp.rb')) + "\n" + File.read(fixture))
bytecode = File.join(dir, 'app.mrb')
abort unless system(ENV.fetch('MRBC'), '-o', bytecode, combined)
flags = Chiburu::Features.new(File.binread(bytecode), real_host: true).configuration(File.join(root, 'runtime'), host_bridge: true, real_host: true, error_details: true)
Chiburu::Tasks.with_rite_capacities(bytecode, flags) do |irep_flags|
  args = [ENV.fetch('RUSTC'), *Chiburu::Tasks.rust_flags, '--extern', "libm=#{root}/.build/libm.rlib", *irep_flags, *flags.flat_map { |flag| ['--cfg', flag] }, File.join(root, 'runtime/src/lib.rs'), '-o', File.join(dir, 'app.wasm')]
  abort unless system(*args)
end
abort unless system('node', File.join(root, 'test/static-regexp-integration.mjs'), dir)
passed = [{file: File.basename(reference), line: upstream.location.start_line, name: label, status: 'passed', runner: 'Chiburu WASM'}]
passed += scope_tests.map { |node| {file: File.basename(scope_reference), line: node.location.start_line, name: node.arguments.arguments.first.unescaped, status: 'passed', runner: 'Chiburu WASM'} }
File.write(File.join(dir, 'upstream-passed.json'), JSON.pretty_generate(passed) + "\n")
