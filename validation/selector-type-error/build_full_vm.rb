# frozen_string_literal: true
require 'json'
require_relative '../../compiler/ruby/host/compiler_entry'

prepared_path, core_path, wat_path = ARGV
abort 'usage: build_full_vm.rb prepared.json core.json full.wat' unless wat_path
snapshot = JSON.parse(File.binread(prepared_path), max_nesting: false).fetch('snapshot')
program = ChiburuPrototype::RubyIR::Program.new(snapshot)
core = ChiburuPrototype::RubyIR::CoreBuildArtifact
store = core::Store.new(JSON.parse(File.binread(core_path)), mrbc: ENV.fetch('MRBC'))
emission, = core.within(store) { ChiburuWIT.compile_prepared(program, release: false) }
File.write(wat_path, emission.to_s)
