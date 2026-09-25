# frozen_string_literal: true
require "fileutils"
require "tempfile"

module Chiburu
  # Publish only a completed output. Tempfile removes the partial file on failure.
  def self.atomic(path)
    FileUtils.mkdir_p(File.dirname(path))
    Tempfile.create([".chiburu-", ".tmp"], File.dirname(path)) do |file|
      file.close
      yield file.path
      File.rename(file.path, path)
    end
  end

  def self.write(path, content, if_changed: false)
    return if if_changed && File.file?(path) && File.binread(path) == content.b
    atomic(path) { |temporary| File.binwrite(temporary, content) }
  end
end
