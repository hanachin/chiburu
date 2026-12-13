# frozen_string_literal: true
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'regexp_literal_lowering'
require_relative 'capture_support'
require_relative 'core_library_source'

module ChiburuPrototype
  module RegexpCoreGraft
    METHOD_KEY = 'Regexp#named_captures'.freeze

    def self.apply(snapshot, app_rite, mrbc: ENV['MRBC'])
      require_relative '../../capture/regexp_graft'
      program = RubyIR::Program.from_runtime(snapshot)
      RubyIR::RegexpGraft.apply(program, app_rite, mrbc: mrbc).snapshot
    end
  end
end
