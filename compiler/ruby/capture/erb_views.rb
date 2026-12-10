# frozen_string_literal: true

require 'erb'
require 'digest'
require 'prism'

module ChiburuPrototype
  module RubyIR
    # Expand Sinatra's named, file-backed ERB calls in explicitly selected source files.
    class ErbViews < Prism::Visitor
      def self.resolve(entry, mapping)
        raise ArgumentError, 'erb_views must map Ruby source paths to view directories' unless mapping.is_a?(Hash)
        base = File.dirname(File.expand_path(entry))
        mapping.to_h do |source, views|
          path = File.realpath(source, base)
          directory = File.realpath(views, base)
          raise ArgumentError, "invalid ERB source or directory: #{source}, #{views}" unless File.file?(path) && File.directory?(directory)
          [path, directory]
        end
      end

      def initialize(path, directory)
        @path, @directory = path, directory
        @serial = 0
      end

      def expand(source)
        @prefix = "__chiburu_erb_#{Digest::SHA256.hexdigest(source)[0, 12]}"
        rewrite(source, @path)
      end

      def visit_class_node(node)
        in_scope(node) { super }
      end

      def visit_module_node(node)
        in_scope(node) { super }
      end

      def visit_call_node(node)
        return super unless node.name == :erb && !node.receiver

        error(node, 'place erb inside a class or module') unless @methods
        error(node, 'passing a block to erb is unsupported') if node.block
        name, options, *other = node.arguments&.arguments || []
        error(node, 'expected erb :name with literal locals: and layout: options') unless name.is_a?(Prism::SymbolNode) &&
          other.empty? && (!options || options.is_a?(Prism::KeywordHashNode))
        opts = options ? pairs(options) : {}
        error(node, 'supported options are locals: and layout:') unless (opts.keys - %w[locals layout]).empty?
        locals = opts['locals']
        error(node, 'locals must be a literal hash') if locals && !locals.is_a?(Prism::HashNode)
        values = locals ? pairs(locals) : {}
        error(node, 'locals must have valid parameter names') unless values.keys.all? { |key|
          key.match?(/\A[a-z_][a-zA-Z0-9_]*\z/) && Prism.parse("def f(#{key}); end").success?
        }

        layout = case (option = opts['layout'])
                 when nil then 'layout' if @file == @path && File.file?(File.join(@directory, 'layout.erb'))
                 when Prism::FalseNode then nil
                 when Prism::SymbolNode then option.unescaped
                 else error(node, 'layout must be false or a literal symbol')
                 end
        args = values.keys.join(', ')
        body = template(name.unescaped, args, node)
        renderer = method_name
        signature = ['_template', *opts.keys.map { |key| "#{key}:" }].join(', ')
        arguments = values.keys.map { |key| "locals[:#{key}]" }.join(', ')
        if layout
          frame = template(layout, args, node)
          # Ruby evaluates the template once, even if its layout yields twice.
          # Keep the same local values for both renders.
          code = "body = #{body}(#{arguments})\n#{frame}(#{arguments}) { body }"
        else
          code = "#{body}(#{arguments})"
        end
        @methods << "def #{renderer}(#{signature})\n#{code}\nend\n"
        @edits << [node.message_loc.start_offset, node.message_loc.length, renderer]
        super
      end

      private

      def in_scope(node)
        parent, cache = @methods, @templates
        @methods, @templates = [], {}
        yield
        @edits << [node.end_keyword_loc.start_offset, 0, "\nprivate\n#{@methods.join("\n")}\n"] unless @methods.empty?
      ensure
        @methods, @templates = parent, cache
      end

      def pairs(hash)
        hash.elements.to_h do |pair|
          error(hash, 'expected literal symbol keys') unless pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode)
          [pair.key.unescaped, pair.value]
        end.tap { |values| error(hash, 'duplicate option or local name') unless values.size == hash.elements.size }
      end

      def method_name
        @serial += 1
        "#{@prefix}_#{@serial}"
      end

      def template(name, args, call)
        key = [name, args]
        return @templates.fetch(key) if @templates.key?(key)

        error(call, "invalid template name #{name.inspect}") unless name.match?(%r{\A[\w-]+(?:/[\w-]+)*\z})
        path = File.join(@directory, "#{name}.erb")
        error(call, "missing template #{path}") unless File.file?(path)
        text = File.read(path, encoding: 'UTF-8')
        error(call, "expected UTF-8 in #{path}") unless text.valid_encoding?
        buffer = '__erb_out'
        buffer += '_' while args.split(', ').include?(buffer) || text.include?(buffer)
        body = ERB.new(text, trim_mode: '<>', eoutvar: buffer).src
        method = @templates[key] = method_name
        @methods << rewrite("def #{method}(#{args})\n#{body}\nend\n", path)
        method
      end

      def rewrite(source, file)
        previous_file, previous_edits = @file, @edits
        @file, @edits = file, []
        tree = Prism.parse(source, filepath: file)
        raise ArgumentError, "#{file}: #{tree.errors.map(&:message).join(', ')}" unless tree.success?
        visit(tree.value)
        bytes = source.b
        @edits.sort_by(&:first).reverse_each { |start, length, code| bytes[start, length] = code.b }
        bytes.force_encoding(source.encoding)
      ensure
        @file, @edits = previous_file, previous_edits
      end

      def error(node, message)
        raise ArgumentError, "#{@file}:#{node.location.start_line}: #{message}"
      end
    end
  end
end
