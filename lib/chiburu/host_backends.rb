# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'pathname'
require_relative 'rite'

module Chiburu
  # URL paths are source paths: json://value => host/json/value.mjs.
  # Underscore directories contain helpers, never resources.
  class HostBackends
    def initialize(root)
      @root = File.expand_path(root)
    end

    def available
      Dir[File.join(@root, 'host', '**', '*.mjs')].sort.to_h do |path|
        relative = path.delete_prefix(File.join(@root, 'host') + '/')
        parts = relative.delete_suffix('.mjs').split('/')
        next [nil, nil] if parts.size < 2 || parts.any? { |part| part.start_with?('_') }
        [parts.shift + '://' + parts.join('/'), path]
      end.reject { |key, _| key.nil? }
    end

    def selection(bytes)
      rbs = File.read(File.join(@root, 'sig/chiburu.rbs'))
      rite = Rite.new(bytes, rbs: rbs)
      urls = []
      unknown = []
      rite.typed_calls.each do |call|
        next unless %w[read write delete].include?(call[:method])
        next if (call[:receiver] & [:unknown, :'rbs_singleton:Host']).empty?
        url = direct_url(rite, call)
        if url.is_a?(String) && url.match?(%r{\A[a-z][a-z0-9+.-]*://})
          urls << url
        else
          unknown << {pc: call[:pc], method: call[:method]}
        end
      end
      # Reflection and instructions outside TypeVM's supported subset cannot
      # prove a closed resource set. Retain every backend, and report why.
      reflective = rite.calls.any? { |call| call[:method].nil? || (%w[send __send__ public_send].include?(call[:method]) && !call[:dynamic_name]) || %w[method public_method singleton_method].include?(call[:method]) }
      unknown << {reason: 'dynamic dispatch or extended opcode'} if reflective || rite.names.any? { |name| name.start_with?('EXT') || name == 'ALIAS' }
      known = available
      missing = urls.uniq - known.keys
      raise ArgumentError, "Host backend missing: #{missing.join(', ')}" unless missing.empty?
      {urls: (unknown.empty? ? urls.uniq : known.keys).sort, unresolved: unknown,
       mode: unknown.empty? ? 'selected' : 'conservative'}
    end

    # Only prune from a fresh literal in the call argument register. A String
    # kept in a local/constant can have aliases or be mutated after loading.
    # TypeVM literals alone do not establish that immutability contract.
    def direct_url(rite, call)
      record = rite.records.find { |row| rite.send(:instructions_for, row).any? { |ins| ins[:pc] == call[:pc] } }
      return unless record
      instructions = rite.send(:instructions_for, record)
      site = instructions.index { |ins| ins[:pc] == call[:pc] }
      argument = rite.bytes.getbyte(call[:pc] + 1) + 1
      instructions.take(site).reverse_each do |ins|
        name = ins[:name]
        target = rite.bytes.getbyte(ins[:pc] + 1)
        if target == argument
          return call.dig(:argument_literals, 0) if name == 'STRING'
          return
        end

        # A MOVE from the URL register creates an alias.
        return if name == 'MOVE' && rite.bytes.getbyte(ins[:pc] + 2) == argument

        # Later arguments use higher registers and cannot replace the URL.
        next if target > argument
        next if name.match?(/\A(?:LOAD|GETCONST|STRING)/)
        return
      end
      nil
    end

    def registry(urls)
      imports = []
      rows = urls.each_with_index.map do |url, index|
        path = available.fetch(url).delete_prefix(File.join(@root, 'host') + '/')
        imports << "import * as backend#{index} from #{JSON.generate('./' + path)};"
        "  #{JSON.generate(url)}:backend#{index}"
      end
      imports.join("\n") + "\nexport default {\n#{rows.join(",\n")}\n};\n"
    end

    def build
      report = selection(File.binread(File.join(@root, 'app/app.mrb')))
      # Rebuild this owned directory so a removed URL cannot leave stale JS.
      destination = File.join(@root, 'dist')
      staging = File.join(@root, '.build', 'host-dist')
      FileUtils.rm_rf(staging)
      FileUtils.mkdir_p(staging)
      generated = {'host/registry.mjs' => registry(report[:urls])}
      unless report[:urls].any? { |url| url.start_with?('regexp://') }
        generated['app/regexp.mjs'] = "export default undefined;\n"
      end
      files = copy_graph('worker.mjs', staging, generated)
      # Metadata supports the Node adapter as well as artifact inspection.
      %w[routes.json regexp.json regexp-runtime.json].each do |name|
        source = File.join(@root, 'app', name)
        FileUtils.cp(source, File.join(staging, 'app', name)) if File.file?(source)
      end
      File.write(File.join(staging, 'host-resources.json'), JSON.pretty_generate(report.merge(files: files.sort)) + "\n")
      FileUtils.mkdir_p(destination)
      # CLI is a separate build target; preserve it and package archives.
      Dir.children(destination).each { |name| FileUtils.rm_rf(File.join(destination, name)) unless name == 'cli' || name.end_with?('.tar.gz') }
      Dir.children(staging).each { |name| FileUtils.mv(File.join(staging, name), destination) }
      warn "Host URL selection is conservative (#{report[:unresolved].size} unresolved sites); see dist/host-resources.json" unless report[:unresolved].empty?
      report
    end

    # This stages modules; Wrangler resolves npm dependencies and bundles JS.
    # Local imports, re-exports, literal import(), and require() are copied.
    def copy_graph(entry, destination, generated, seen = [])
      return seen if seen.include?(entry)
      raise ArgumentError, "Host dependency outside project: #{entry}" if entry == '..' || entry.start_with?('../') || Pathname.new(entry).absolute?
      seen << entry
      source = generated.fetch(entry) { File.binread(File.join(@root, entry)) }
      output = File.join(destination, entry)
      FileUtils.mkdir_p(File.dirname(output))
      File.binwrite(output, source)
      return seen unless entry.match?(/\.[cm]?js\z/)
      specs = source.scan(/\b(?:from\s*|import\s*(?:\(\s*)?|require\s*\(\s*)['"]([^'"]+)['"]/).flatten
      specs.select { |spec| spec.start_with?('.') }.each do |spec|
        dependency = Pathname.new(File.join(File.dirname(entry), spec)).cleanpath.to_s
        copy_graph(dependency, destination, generated, seen)
      end
      seen
    end
  end
end
