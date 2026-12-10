# frozen_string_literal: true
require 'rbs'
require 'json'
require 'digest'
require 'fileutils'
require 'tempfile'

module ChiburuPrototype
  # Private analysis cache, never a source of user-supplied type contracts.
  # The envelope keeps RBS and its dependencies in a single atomic write.
  # Current consumer: pure required-argument Symbol transfer for one context.
  class RbsAnalysisCache
    SCHEMA = 'contextual-rbs-analysis-cache-v1'
    DEPENDENCIES = %w[rbs_analysis_cache.rb fixed_required_symbol_flow.rb
      argument_prefix_relations.rb method_entry_name_flow.rb closure_values.rb
      selector_execution_closure.rb].freeze
    MAX_BYTES = 1_048_576

    def self.fingerprint
      Digest::SHA256.hexdigest(JSON.generate([
        RUBY_ENGINE, RUBY_VERSION, RBS::VERSION,
        DEPENDENCIES.map { |name| [name, Digest::SHA256.file(File.join(__dir__, name)).hexdigest] }
      ]))
    end

    def initialize(directory:)
      @directory = File.expand_path(directory)
      @fingerprint = self.class.fingerprint
      @memory = {}
      @counts = Hash.new(0)
    end

    def summary
      {'schema'=>SCHEMA, 'enabled'=>true, 'scope'=>'invocation-local required Symbol arguments',
       'counts'=>@counts.dup, 'global_method_contract'=>false}
    end

    # The caller must revalidate the current semantic gate before fetch.
    # Input values are freshly derived from the current caller. Hashing the
    # record also invalidates on changes to the callee body or frame layout.
    def fetch(record:, input:)
      dependencies = {'schema'=>SCHEMA, 'analyzer'=>@fingerprint,
        'record_sha256'=>Digest::SHA256.hexdigest(JSON.generate(record)), 'input'=>input}
      key = Digest::SHA256.hexdigest(JSON.generate(dependencies))
      if @memory.key?(key)
        @counts['memory_hits'] += 1
        return @memory.fetch(key)
      end
      path = File.join(@directory, "#{key}.json")
      cached = read(path, dependencies)
      if cached
        @counts['disk_hits'] += 1
        return @memory[key] = freeze_rows(cached)
      end
      @counts['misses'] += 1
      # Errors in the analysis itself must not be hidden as cache I/O errors.
      result = freeze_rows(yield)
      rbs = encode(result, input.fetch('required_count'))
      if rbs
        write(path, dependencies.merge('rbs'=>rbs, 'rbs_sha256'=>Digest::SHA256.hexdigest(rbs)))
      else
        @counts['unsupported_results'] += 1
      end
      @memory[key] = result
    end

    private

    def freeze_rows(rows)
      rows.to_h { |index, names| [index, names.map { |name| name.dup.freeze }.freeze] }.freeze
    end

    def encode(rows, count)
      return unless count.is_a?(Integer) && count.between?(1, 31) && rows.is_a?(Hash) &&
        rows.keys.all? { |index| index.is_a?(Integer) && index.between?(1, count) }
      return unless rows.values.all? do |names|
        names.is_a?(Array) && names.length.between?(1, 16) && names == names.uniq.sort &&
          names.all? { |name| name.is_a?(String) && !name.empty? && name.valid_encoding? && name.bytesize <= 4096 }
      end
      params = (1..count).map do |index|
        names = rows[index]
        names ? "(#{names.map { |name| ":#{name.dump}" }.join(' | ')})" : 'untyped'
      end
      "interface _ChiburuCachedArguments\n  def call: (#{params.join(', ')}) -> untyped\nend\n"
    end

    def decode(text, count)
      _buffer, directives, declarations = RBS::Parser.parse_signature(text)
      return unless directives.empty? && declarations.one?
      decl = declarations.first
      return unless decl.is_a?(RBS::AST::Declarations::Interface) && decl.members.one?
      member = decl.members.first
      return unless member.is_a?(RBS::AST::Members::MethodDefinition) && member.overloads.one?
      type = member.overloads.first.method_type.type
      return unless type.required_positionals.length == count
      rows = {}
      type.required_positionals.each_with_index do |param, index|
        next if param.type.is_a?(RBS::Types::Bases::Any)
        alternatives = param.type.is_a?(RBS::Types::Union) ? param.type.types : [param.type]
        return unless alternatives.all? { |t| t.is_a?(RBS::Types::Literal) && t.literal.is_a?(Symbol) }
        rows[index + 1] = alternatives.map { |t| t.literal.to_s }.uniq.sort
      end
      # Enforce exactly our supported syntax, including name, return, flags,
      # keywords, type parameters and block shape. No extra authority slips in.
      rows if encode(rows, count) == text
    end

    def read(path, dependencies)
      return unless File.file?(path)
      if File.size(path) > MAX_BYTES
        @counts['invalid_entries'] += 1
        return
      end
      row = JSON.parse(File.read(path))
      unless row.is_a?(Hash) && row.reject { |key, _| %w[rbs rbs_sha256].include?(key) } == dependencies &&
          row['rbs'].is_a?(String) && Digest::SHA256.hexdigest(row['rbs']) == row['rbs_sha256']
        @counts['invalid_entries'] += 1
        return
      end
      result = decode(row['rbs'], dependencies.fetch('input').fetch('required_count'))
      @counts['invalid_entries'] += 1 unless result
      result
    rescue StandardError
      @counts['invalid_entries'] += 1
      nil
    end

    def write(path, envelope)
      text = JSON.generate(envelope)
      return if text.bytesize > MAX_BYTES
      # Parse before persisting: unsupported literal encodings are not cached.
      return unless decode(envelope.fetch('rbs'), envelope.fetch('input').fetch('required_count'))
      FileUtils.mkdir_p(@directory)
      Tempfile.create(['.rbs-cache-', '.tmp'], @directory) do |file|
        file.write(text); file.flush; file.fsync
        File.rename(file.path, path)
      end
      @counts['writes'] += 1
    rescue StandardError
      @counts['write_errors'] += 1
      nil
    end
  end
end
