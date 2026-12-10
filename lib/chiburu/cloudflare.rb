# frozen_string_literal: true

module Cloudflare
  class Environment
    def initialize(d1_bindings)
      @bindings = {}
      d1_bindings.each do |name|
        name = name.to_s
        @bindings[name] = D1.new(name)
      end
    end

    def [](name)
      @bindings[name.to_s]
    end

    def method_missing(name, *args)
      if args.empty? && !block_given?
        binding = self[name]
        return binding unless binding.nil?
      end
      super
    end

    def respond_to_missing?(name, include_private = false)
      !self[name].nil? || super
    end
  end

  class Rack
    def initialize(app, d1:)
      @app = app
      @cloudflare = Environment.new(d1)
    end

    def call(env)
      env["cloudflare.env"] = @cloudflare
      @app.call(env)
    end
  end

  class D1
    class Blob
      attr_reader :bytes

      def initialize(bytes)
        @bytes = bytes
      end
    end

    class Result
      attr_reader :rows, :changes, :last_row_id

      def initialize(result)
        @rows = result["rows"]
        @changes = result["changes"]
        @last_row_id = result["last-row-id"]
      end
    end

    class Statement
      def initialize(database, sql, params = [])
        @database = database
        @sql = sql
        @params = params
      end

      def bind(*params)
        Statement.new(@database, @sql, params.map { |value| encode_parameter(value) })
      end

      def first
        D1.execute(@database, @sql, @params, "first")["rows"][0]
      end

      def run
        Result.new(D1.execute(@database, @sql, @params, "run"))
      end
      alias all run

      private

      def encode_parameter(value)
        kind, text, bytes = case value
        when nil then [0, "", ""]
        when Integer then [1, value.to_s, ""]
        when Float then [2, value.to_s, ""]
        when String then [3, value.dup.freeze, ""]
        when Blob then [4, "", value.bytes.dup.freeze]
        when false then [5, "", ""]
        when true then [6, "", ""]
        else
          raise TypeError, "unsupported D1 parameter"
        end
        {"kind" => kind, "text" => text, "bytes" => bytes}
      end
    end

    def initialize(name)
      @name = name.dup.freeze
    end

    def prepare(sql)
      raise TypeError, "D1 SQL must be a String" unless sql.is_a?(String)
      Statement.new(@name, sql.dup.freeze)
    end

    def self.execute(database, sql, params, action)
      __wit_execute(database, sql, params, action)
    end
  end
end
