# frozen_string_literal: true
require "rubygems/package"
require "zlib"
require_relative "files"

module Chiburu
  class Package
    NAME = "chiburu"
    ROOT_FILES = %w[LICENSE THIRD_PARTY_LICENSES README.md README.ja.md runtime/rack.rb runtime/regexp.rb runtime/regexp-dynamic.rb regexp-host.mjs regexp-dynamic-host.mjs Rakefile Gemfile Gemfile.lock gemset.nix flake.nix package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc .ruby-version .gitignore worker.mjs worker-runtime.mjs rack.mjs services.mjs time-host.mjs wrangler.toml bridge.mjs dev.mjs server.mjs verify-rack.mjs].freeze
    DIRECTORIES = %w[host app docs lib sig runtime/src runtime/core test tests tools].freeze

    def initialize(root) = @root = File.expand_path(root)

    def files
      list = ROOT_FILES.map { |name| File.join(@root, name) }
      list.concat(%w[runtime/routes.rb routes-host.mjs params-host.mjs].map { |name| File.join(@root, name) })
      list << File.join(@root, "app.rb") if File.file?(File.join(@root, "app.rb"))
      list.concat(DIRECTORIES.flat_map { |directory| Dir[File.join(@root, directory, "**/*")].select { |file| File.file?(file) } })
      list.reject! { |file| file.end_with?('/app/routes.json', '/app/routes.mjs') }
      list.reject! { |file| file.include?('/tools/vendor/') }
      list.reject { |file| file.end_with?(".mrb", ".wasm", ".rlib", ".o", ".so", ".dylib", ".a") || file.end_with?("/app/combined.rb", "/app/regexp.mjs", "/app/regexp.json", "/app/regexp-runtime.json", "/tests/rack-combined.rb") || file.match?(%r{/runtime/core/iteration[^/]*(?:\.rs|-(?:opcodes|calls)\.json)\z}) || file.end_with?("/runtime/core/iteration-enumerable.rb") }.sort
    end

    def create
      destination = File.join(@root, "dist", "#{NAME}.tar.gz")
      FileUtils.mkdir_p(File.dirname(destination))
      temporary = destination + ".tmp"
      Zlib::GzipWriter.open(temporary) do |gzip|
        Gem::Package::TarWriter.new(gzip) do |tar|
          files.sort.each do |file|
            relative = file.delete_prefix(@root + "/")
            tar.add_file_simple("#{NAME}/#{relative}", File.stat(file).mode & 0o777, File.size(file)) do |entry|
              File.open(file, "rb") { |input| IO.copy_stream(input, entry) }
            end
          end
        end
      end
      File.rename(temporary, destination)
      puts "Package: #{destination} (#{File.size(destination)} bytes)"
      destination
    ensure
      FileUtils.rm_f(temporary) if temporary
    end
  end
end
