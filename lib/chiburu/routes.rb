# frozen_string_literal: true
require 'json'
require 'open3'
require 'tempfile'
require 'rbconfig'
require 'prism'

module Chiburu
  class Routes
    def self.required?(source)
      parsed = Prism.parse(source)
      raise ArgumentError, parsed.errors.map(&:message).join('; ') unless parsed.success?
      found = false
      visit = lambda do |node|
        found = true if node.is_a?(Prism::ConstantPathNode) && node.name == :App &&
          node.parent.is_a?(Prism::ConstantReadNode) && node.parent.name == :Chiburu
        node.compact_child_nodes.each { |child| visit.call(child) }
      end
      visit.call(parsed.value)
      found
    end

    # Setup runs with build Ruby; registered route blocks are never invoked.
    def self.manifest(source, runtime:, directory:)
      return {version: 1, routes: []} unless required?(source)
      Tempfile.create(['chiburu-routes', '.json']) do |output|
        collector = <<~RB
          require 'json'
          load #{runtime.dump}
          module Chiburu
            def self.focus; end
            def self.run(app)
              raise 'only one route application is supported' if @route_app
              raise 'route application must inherit Chiburu::App' unless app.is_a?(Chiburu::App)
              @route_app = app
            end
            def self.route_manifest
              raise 'Chiburu.run(app) is required' unless @route_app
              rows = []
              @route_app.class.handlers.each do |method, patterns|
                patterns.each_key { |pattern| rows << {method: method, pattern: pattern} }
              end
              {version: 1, routes: rows}
            end
          end
          #{source}
          File.write(#{output.path.dump}, JSON.generate(Chiburu.route_manifest))
        RB
        stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-e', collector, chdir: directory)
        raise "route setup failed: #{stderr}\n#{stdout}" unless status.success?
        JSON.parse(File.read(output.path))
      end
    end
  end
end
