# frozen_string_literal: true

require_relative '../rack_release'
require_relative '../../build/external_services'
require 'tmpdir'

options = File.read(File.join(__dir__, 'options.json'))
spec = JSON.parse(options).fetch('host_services').first
# An application cannot claim a trusted representation or a bundled primitive.
[[spec, spec], [spec.merge('codec' => 'optional-object')], [spec.merge('class' => 'Cloudflare::D1')],
 [spec.merge('factory' => 'bad()')], [spec.merge('async' => 'true')]].each do |invalid|
  begin
    ChiburuBuild::ExternalServices.application(invalid)
    raise 'invalid service registration accepted'
  rescue ArgumentError
    # Expected before capture or code generation.
  end
end

directory = JSON.parse(File.read(File.join(__dir__, 'directory.json')))
service = directory.fetch('host_services').first
maps = service.fetch('row_maps')
[{'missing' => maps['messages']}, {'messages' => {'key' => 'wrong'}},
 {'search' => maps['search'].merge('variants' => ['absent'])},
 {'search' => maps['search'].merge('tag' => 'label')},
 {'messages' => maps['messages'].merge('variants' => [true])}].each do |invalid|
  begin
    ChiburuBuild::ExternalServices.application([service.merge('row_maps' => invalid)])
    raise 'invalid row mapping accepted'
  rescue ArgumentError
    # Reject incompatible WIT declarations at build time.
  end
end

# Opting out does not consume a bit. When no bit remains, the conversion
# still applies and the operation uses the public record layout.
flags = lambda do |mapping|
  search, messages = ChiburuBuild::ExternalServices.operations(service.merge('row_maps' => mapping), [1 << 31])
  [search.dig('result', 'args', 0, 'fields', 'results', 'row_map', 'flag'),
   messages.dig('result', 'args', 0, 'row_map', 'flag')]
end
raise 'row map flag exhaustion' unless flags.call(maps) == [1 << 31, 0]
opt_out = maps.merge('search' => maps['search'].merge('share_layout' => false))
raise 'disabled layout consumed a flag' unless flags.call(opt_out) == [0, 1 << 31]

node = ENV.fetch('NODE', 'node')
env = {'CHIBURU_BUILD_OPTIONS' => options}
Dir.mktmpdir('chiburu-host-services-') do |root|
  # Registering a service does not make it reachable.
  unused = RackRelease.build(File.join(RackRelease::ROOT, 'examples/hello/app.rb'), File.join(root, 'unused'), environment: env)
  info = JSON.parse(File.read(File.join(unused, 'release.json')))
  raise 'unused Host dependency' if info.fetch('requires_jspi') || info.fetch('host_operations').include?('kv.get') ||
                                    File.read(File.join(unused, 'app.mjs')).include?('createKV')

  %w[1 0].each do |gc|
    release = RackRelease.build(File.join(__dir__, 'app.rb'), File.join(root, "kv-#{gc}"),
                                environment: env.merge('CHIBURU_REQUEST_GC' => gc))
    args = gc == '1' && ENV['CHIBURU_TEST_WORKERD'] == '1' ? ['--workerd'] : []
    system(node, File.join(__dir__, 'check.mjs'), release, *args, exception: true)
  end

  %w[1 0].each do |gc|
    release = RackRelease.build(File.join(__dir__, 'directory.rb'), File.join(root, "directory-#{gc}"),
                                environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(directory), 'CHIBURU_REQUEST_GC' => gc})
    system(node, File.join(__dir__, 'check_directory.mjs'), release, exception: true)
  end

  combined = RackRelease.build(File.join(__dir__, 'composed.rb'), File.join(root, 'both'), environment: env)
  system(node, File.join(__dir__, 'composed.mjs'), combined, exception: true)
end
