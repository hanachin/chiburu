# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require_relative 'rack_release'

module StaticRackChecks
  ORACLE = <<~'RUBY'
    module Chiburu
      def self.run(app); @app_class = app.class; end
      def self.app; @app_class.new; end
    end
  RUBY

  module_function

  def compare(name, cases, body: nil, source: nil, oracle: :mruby, includes: [], excludes: [], join: nil, refusal: nil, release_adapter: false, timestamps: nil, optional_request_fields: nil, environment: {})
    Dir.mktmpdir("chiburu-#{name}-") do |directory|
      if body
        source = File.join(directory, 'app.rb')
        File.write(source, "class StaticCollectionPorts\n#{body}\nend\nChiburu.run StaticCollectionPorts.new\n")
      end
      build = File.join(directory, 'build')
      begin
        environment = { 'WASM_OPT' => '' }.merge(environment)
        environment['CHIBURU_STATIC_DIAGNOSTICS'] = '1' unless includes.empty? && excludes.empty?
        environment['CHIBURU_BUILD_OPTIONS'] = JSON.generate(optional_request_fields: optional_request_fields) if optional_request_fields
        release = RackRelease.build(source, build, environment: environment)
      rescue RackRelease::BuildFailed => error
        raise unless refusal && error.message.include?(refusal)

        raise "#{name}: failed build published Wasm" if File.exist?(File.join(build, 'static', 'release', 'app.wasm'))

        puts "#{name}: compilation refused as expected"
        next
      end
      raise "#{name}: expected compilation to refuse with #{refusal}" if refusal

      wasm = File.join(release, 'app.wasm')
      unless includes.empty? && excludes.empty? && !join && !block_given?
        manifest = JSON.parse(File.read(File.join(build, 'static', 'compiled', 'manifest.json')))
      end
      unless includes.empty? && excludes.empty?
        functions = manifest.fetch('function_locals').fetch('retained_functions')
        includes.each { |function| raise "#{name}: missing #{function}" unless functions.include?(function) }
        excludes.each { |function| raise "#{name}: unexpected #{function}" if functions.include?(function) }
      end
      yield manifest if block_given?
      if join
        counts = manifest.fetch('continuation_boundary_diagnostics').fetch('counts')
        raise "#{name}: missing #{join}" unless counts.fetch("Joined:#{join}", 0).positive?
      end

      requests = cases.map do |row|
        next row if row.is_a?(Hash)

        first, second, shift, alt = row
        { 'PATH_INFO' => first, 'QUERY_STRING' => second }.tap do |fields|
          fields['HTTP_X_SHIFT'] = shift if shift
          fields['HTTP_X_ALT'] = alt if alt
        end
      end
      requests_path = File.join(directory, 'requests.json')
      rows = requests.each_with_index.map do |fields, index|
        entries = fields.flat_map do |key, value|
          [sized(key), sized(value)]
        end.join
        payload = [fields.length].pack('V') + entries + [0].pack('V')
        replies = timestamps ? timestamps.fetch(index) : []
        { id: index.to_s, raw_hex: payload.unpack1('H*'),
          host: replies.map { |reply|
            reply.is_a?(String) ? { error: reply } : { hex: [reply, 0].pack('q<V').unpack1('H*') }
          } }
      end
      File.write(requests_path, JSON.generate(rows))
      node = ENV.fetch('NODE', 'node')
      unless release_adapter
        actual = JSON.parse(capture(node, File.join(__dir__, 'execute_host.mjs'), wasm, requests_path, '--reject-imports'))
      end
      references = oracle.respond_to?(:call) ? [oracle] : Array(oracle)
      references.each do |reference|
        if reference.respond_to?(:call)
          expected = requests.map { |request| response_frame(200, reference.call(request)) }
          reference = 'expected bodies'
        else
          expected = oracle_output(source, requests, directory, reference)
        end
        if release_adapter
          expected_path = File.join(directory, 'expected.json')
          expected_rows = expected.map.with_index { |hex, i| {id: i.to_s, status: 0, hex: hex, calls: rows[i][:host]} }
          File.write(expected_path, JSON.generate(expected_rows))
          capture(node, File.join(__dir__, 'execute_backend_release.mjs'), release, requests_path, expected_path)
          puts "#{name}: #{cases.size} Rack responses matched #{reference}"
          next
        end
        unless actual.size == cases.size && expected.size == cases.size
          raise "#{name}: expected #{cases.size} results, got #{actual.size} from Wasm and #{expected.size} from #{reference}"
        end
        actual.zip(expected).each_with_index do |(response, expected_hex), index|
          next if response['id'] == index.to_s && response['status'] == 0 && response['hex'] == expected_hex

          raise "#{name} case #{index + 1} #{cases[index].inspect}: Wasm returned #{response.inspect}, expected #{expected_hex} from #{reference}"
        end
        puts "#{name}: #{cases.size} Rack responses matched #{reference}"
      end
    end
  end

  def sized(bytes)
    [bytes.bytesize].pack('V') + bytes.b
  end

  def response_frame(status, body)
    ([status, 0].pack('V2') + sized(body)).unpack1('H*')
  end

  def oracle_output(source, requests, directory, oracle)
    file = File.join(directory, 'oracle.rb')
    # String#dump keeps NUL and invalid UTF-8 out of the generated source.
    vectors = requests.map do |fields|
      entries = fields.map do |key, value|
        # Preserve arbitrary Rack bytes. A dumped escape alone produces a
        # UTF-8 literal, which mruby 4.1 correctly rejects in String#split.
        binary = !value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        "#{key.dump} => #{value.b.dump}#{'.b' if binary}"
      end
      "{#{entries.join(', ')}}"
    end
    program = ORACLE + File.read(source) + "\n[#{vectors.join(",\n")}].each do |request|\n" + <<~'RUBY'
        status, headers, parts = Chiburu.app.call(request)
        raise 'Unexpected oracle headers' unless headers.empty?
        body = parts.join
        print status.to_s, ':', body.bytesize.to_s, ':', body
      end
    RUBY
    File.write(file, program)
    ruby = oracle == :mruby ? ENV.fetch('MRUBY_REFERENCE') { ENV.fetch('MRUBY', 'mruby') } : ENV.fetch('RUBY', RbConfig.ruby)
    data = capture(ruby, file)
    offset = 0
    requests.map do
      status_end = data.index(':', offset)
      size_end = status_end && data.index(':', status_end + 1)
      raise "Invalid oracle output for #{source}" unless size_end

      status = Integer(data.byteslice(offset...status_end), 10)
      size = Integer(data.byteslice(status_end + 1...size_end), 10)
      body = data.byteslice(size_end + 1, size)
      offset = size_end + 1 + size
      raise "Invalid oracle body for #{source}" unless body && body.bytesize == size

      response_frame(status, body)
    end.tap { raise "Trailing oracle output for #{source}" unless offset == data.bytesize }
  end

  def capture(*command)
    output, error, status = Open3.capture3(*command, binmode: true)
    raise "#{command.first} failed (#{status.exitstatus}): #{error}" unless status.success?

    output
  end
end
