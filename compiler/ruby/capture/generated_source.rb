# frozen_string_literal: true

# Compile a closed string of method definitions discovered during analysis.
# Only mrbc sees the source as code. No guest code runs in the build process.
require 'json'
require 'open3'
require 'prism'
require 'tmpdir'
require_relative '../chiburu/lib/rite_lite'

source = STDIN.read.force_encoding(Encoding::UTF_8)
abort 'expected UTF-8 generated source' unless source.valid_encoding?
tree = Prism.parse(source)
abort 'invalid generated Ruby source' unless tree.success?
nodes = tree.value.statements.body
unless !nodes.empty? && nodes.all? { |node| node.is_a?(Prism::DefNode) && !node.receiver }
  abort 'string evaluation requires closed instance method definitions'
end
# Method bodies have independent local scopes. Reject features that would
# expose the synthetic wrapper or need additional source-loader lowering.
abort 'unsupported generated source directive' unless tree.magic_comments.empty?
tree.value.breadth_first_search do |node|
  case node
  when Prism::SourceFileNode, Prism::SourceLineNode, Prism::SourceEncodingNode, Prism::DefinedNode
    abort 'generated code requires source location or defined? lowering'
  end
  false
end
Dir.mktmpdir('chiburu-generated') do |dir|
  path = File.join(dir, 'generated.rb')
  File.write(path, "class Generated\n#{source}\nend\n")
  log, status = Open3.capture2e(ENV.fetch('MRBC'), '-o', path + '.mrb', path)
  abort log unless status.success?
  records = ChiburuPrototype::RiteLite.new(File.binread(path + '.mrb')).records
  abort 'unexpected generated class body' unless records.first[:children] == [1]
  body = records.fetch(1)
  definitions = body[:instructions].filter_map do |op|
    body[:symbols].fetch(op[:args][1]) if op[:op] == 'TDEF'
  end
  abort 'unexpected generated definitions' unless definitions == nodes.map { |node| node.name.to_s }
  STDOUT.write(JSON.generate(records.drop(1)))
end
