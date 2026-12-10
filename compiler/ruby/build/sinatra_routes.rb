# frozen_string_literal: true

require 'prism'

module ChiburuBuild
  # The declaration file is shared by Sinatra and the ahead-of-time Rack router.
  module SinatraRoutes
    ADAPTER = File.expand_path('../host/sinatra_endpoints.rb', __dir__)
    PATH = %r{\A/(?:[A-Za-z0-9_-]+/)*(?:[A-Za-z0-9_-]+|:[a-z_][a-z_0-9]*)\z}

    def self.expand(source, origin)
      parsed = Prism.parse(source, filepath: origin)
      nodes = parsed.value.statements.body
      nodes = nodes.drop(1) if adapter_require?(nodes.first, origin)
      klass = nodes.first
      unless parsed.success? && nodes.size == 1 && klass.is_a?(Prism::ClassNode) &&
             klass.constant_path.is_a?(Prism::ConstantReadNode) && klass.superclass&.slice == 'SinatraEndpoints'
        raise ArgumentError, "#{origin}: expected one route class inheriting SinatraEndpoints"
      end

      lines = ["class #{klass.constant_path.name}", '  def self.new!', '    new', '  end',
               '  def call(env)', '    method = env["REQUEST_METHOD"]',
               '    method = "GET" if method == "HEAD"', '    path = env["PATH_INFO"]']
      Array(klass.body&.body).each do |node|
        verb, path, action = declaration(node, origin)
        guard = "method == #{verb.upcase.dump}"
        prefix, separator, = path.partition(':')
        if separator.empty?
          lines << "    return self.#{action}(env) if #{guard} && path == #{path.dump}"
        else
          lines << "    if #{guard} && path.start_with?(#{prefix.dump})"
          lines << "      segment = path.delete_prefix(#{prefix.dump})"
          lines << "      return self.#{action}(env) unless segment.empty? || segment.include?('/') || segment.include?('?') || segment.include?('#')"
          lines << '    end'
        end
      end
      (lines + ['    unmatched(env)', '  end', 'end', '']).join("\n")
    end

    def self.adapter_require?(node, origin)
      return false unless node.is_a?(Prism::CallNode) && node.name == :require_relative && !node.receiver && !node.block
      args = node.arguments&.arguments
      return false unless args&.size == 1 && args.first.is_a?(Prism::StringNode)

      path = File.expand_path(args.first.unescaped.delete_suffix('.rb') + '.rb', File.dirname(origin))
      File.file?(path) && File.identical?(path, ADAPTER)
    end

    def self.declaration(node, origin)
      args = node.arguments&.arguments if node.is_a?(Prism::CallNode)
      unless args&.size == 3 && node.name == :endpoint && !node.receiver && !node.block &&
             args[0].is_a?(Prism::SymbolNode) && %w[get post].include?(args[0].unescaped) &&
             args[1].is_a?(Prism::StringNode) && args[2].is_a?(Prism::SymbolNode) &&
             args[2].unescaped.match?(/\A[a-z_][a-zA-Z0-9_]*\z/)
        raise ArgumentError, "#{origin}:#{node.location.start_line}: expected endpoint :get or :post, path, action"
      end
      verb, path, action = args.map(&:unescaped)
      unless path == '/' || PATH.match?(path)
        raise ArgumentError, "#{origin}:#{node.location.start_line}: unsupported endpoint path #{path.inspect}"
      end
      [verb, path, action]
    end
  end
end
