# frozen_string_literal: true

require 'digest'
require 'json'
require 'open3'
require 'prism'
require 'tmpdir'
require_relative '../chiburu/lib/defined_constant_lowering'
require_relative '../chiburu/lib/rite_lite'

module ChiburuPrototype
  module RubyIR
    # The analyzer supplies the static arguments and only the keys of the
    # dynamic argument. Run the generator in a copy of the initialized Box.
    class StagedCall
      def initialize(box, references, root)
        @box = box
        @references = references
        @root = root
      end

      def evaluate(query)
        read, write = IO.pipe
        pid = fork do
          read.close
          begin
            Process.setrlimit(:CPU, 5, 5)
            # Encoding defaults are process-wide, even across Ruby::Box.
            # Isolate the text input policy in the generator's child process.
            Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8
            Encoding.default_internal = nil if Encoding.default_internal
            runtime = @box.eval('NativeRiteRuntime')
            @box.eval('NativeRiteGuard.enable')
            result = catch(:stage_refusal) do
              runtime.stage(query, @root, @references, &method(:validate_source))
            end
            result = {error: result} if String === result
            result = [runtime::ENTERED.keys, result] if ENV['CHIBURU_EDIT_SESSION']
            write.write(JSON.generate(result))
          rescue Exception => e
            error = {error: "#{e.class}: #{e.message.to_s.byteslice(0,300)} #{e.backtrace&.first(4)}"}
            write.write(JSON.generate(ENV['CHIBURU_EDIT_SESSION'] ? [runtime::ENTERED.keys, error] : error))
          ensure
            write.close
            exit! 0
          end
        end
        write.close
        output = read.read
        raise Unsupported, 'partial evaluation worker stopped' if output.empty?
        result = JSON.parse(output)
        if ENV['CHIBURU_EDIT_SESSION']
          entered, result = result
          yield entered if block_given?
        end
        return result unless result && result.key?('body')
        origin = Digest::SHA256.hexdigest(JSON.generate(query)) if ENV['CHIBURU_EDIT_SESSION']
        compile(result, origin: origin)
      ensure
        read&.close
        write&.close
        Process.wait(pid) if pid
      end

      # A definition may be wrapped in a lexical class_eval block. No top
      # level executable statements from generated text run in the Box.
      def validate_source(key, source)
        return if key == :eval && /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/.match?(source)
        tree = Prism.parse(source)
        nodes = tree.value.statements.body
        if nodes.size == 1 && (call = nodes.first).is_a?(Prism::CallNode) &&
           %i[class_eval module_eval].include?(call.name) && call.arguments.nil? &&
           call.block.is_a?(Prism::BlockNode) && !call.block.parameters &&
           /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/.match?(call.receiver&.slice.to_s)
          nodes = call.block.body&.body
        end
        unless tree.success? && nodes&.size == 1 && nodes.first.is_a?(Prism::DefNode) && !nodes.first.receiver
          throw :stage_refusal, 'expected a closed method definition'
        end
      end

      def compile(result, origin: nil)
        source = result.delete('body')
        digest = Digest::SHA256.hexdigest(source)
        path = "generated/#{origin || digest}.rb"
        wrapper = "class Generated\n#{source}\nend\n"
        lowering = DefinedConstantLowering.new(path, wrapper)
        sites = lowering.manifest.to_h { |row| [row.fetch('synthetic_name'),row] }
        Dir.mktmpdir('chiburu-stage') do |dir|
          input = File.join(dir,'method.rb')
          File.binwrite(input,lowering.source)
          log,status = Open3.capture2e(ENV.fetch('MRBC'),'-o',input+'.mrb',input)
          raise Unsupported, log unless status.success?
          unit = RiteLite.new(File.binread(input+'.mrb')).records
          raise Unsupported, 'expected one generated method' unless unit[0][:children] == [1] && unit[1][:children] == [2]
          records = unit.drop(2)
          records.each do |record|
            record[:id] -= 1
            record[:children].map! { |id| id-1 }
            record[:instructions].each do |ins|
              next unless ins[:op].include?('SEND')
              site = sites[record[:symbols][ins[:args][1]]]
              next unless site
              record[:generated_path] = site.fetch('source_path')
              (record[:generated_sites] ||= []) << site.merge('pc'=>ins[:pc])
            end
          end
          result.merge('records'=>records, 'digest'=>digest)
        end
      end
    end
  end
end
