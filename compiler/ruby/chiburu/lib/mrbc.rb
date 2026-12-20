# frozen_string_literal: true
require 'open3'

module ChiburuPrototype
  # Standalone mrbc identifies its bytecode and parser, not the mruby release.
  # The 4.0 compiler has the same RITE header but uses a different parser.
  module Mrbc
    def self.version(path)
      raise ArgumentError, 'MRBC must point to mrbc 4.1' unless path && File.file?(path) && File.executable?(path)
      version, status = Open3.capture2e(path, '--version')
      unless status.success? && version.match?(/\Amrbc RITE0400 .*Parser: Prism-\d+\./)
        raise ArgumentError, "mrbc 4.1 required, got #{version.strip}"
      end
      version.strip
    end

    def self.check(path)
      version(path)
      path
    end
  end
end
