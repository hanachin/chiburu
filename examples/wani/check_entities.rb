# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

abort 'usage: ruby examples/wani/check_entities.rb KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'kramdown'
require 'kramdown/utils/entities'

# Several names can have the same code point. Only the last name for a
# given number shares the object stored under that number.
symbols = Kramdown::Utils::Entities
names = symbols::ENTITY_MAP.keys.grep(String)
numbers = [38, 65, 0x96ea, 0x1f600, 0x10ffff]
cases = (names + numbers).map do |key|
  entity = symbols.entity(key)
  number = entity.code_point
  name = key.is_a?(Integer) ? "##{key}" : key
  [name, (entity.equal?(symbols.entity(number)) ? "same:" : "other:") + number.to_s + ":" + entity.char]
end
Dir.mktmpdir('wani-entities') do |dir|
  file = File.join(dir, 'entities.rb')
  File.write(file, <<~'APP')
    require 'kramdown'
    require 'kramdown/utils/entities'
    Chiburu.export(:lookup) do |name|
      key = name.start_with?("#") ? name.delete_prefix("#").to_i : name
      entity = Kramdown::Utils::Entities.entity(key)
      number = entity.code_point
      by_number = Kramdown::Utils::Entities.entity(number)
      (entity.equal?(by_number) ? "same:" : "other:") + number.to_s + ":" + (entity.char || "invalid")
    end
  APP
  options = JSON.generate(capture: {load_path: paths})
  release = RackRelease.build(file, File.join(dir, 'build'), environment: {'CHIBURU_BUILD_OPTIONS' => options})
  output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: JSON.generate(cases), chdir: release)
    import assert from 'node:assert/strict';
    import {readFileSync} from 'node:fs';
    import {instantiate} from './app.mjs';
    const {lookup} = await instantiate(readFileSync('app.wasm'));
    for (const [name, expected] of JSON.parse(readFileSync(0, 'utf8'))) {
      assert.equal(lookup(name), expected, name);
    }
    assert.throws(() => lookup("unknown-entity"), /uncaught Ruby exception/);
  JS
  abort output unless status.success?
  puts "Matched CRuby on #{names.length} named and #{numbers.length} numeric entities."
end
