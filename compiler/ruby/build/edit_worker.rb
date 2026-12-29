# frozen_string_literal: true

module ChiburuBuild
  # Suspend the existing compiler pipe between revisions. All autoload
  # and staged Ruby queries still use the standard, synchronous protocol.
  class EditWorker
    class Replay < StandardError; end

    def initialize
      @fiber = nil
    end

    def available?
      @fiber&.alive?
    end

    def start(&compile)
      close
      @fiber = Fiber.new(&compile)
      @fiber.resume
    end

    def checkpoint(input, line)
      proof = nil
      if line.start_with?('[chiburu.edit] original ')
        proof = JSON.parse(line.delete_prefix('[chiburu.edit] original '))
      elsif line != "[chiburu.edit] ready\n"
        warn line if ENV['CHIBURU_STATIC_VERBOSE'] || ENV['CHIBURU_EDIT_TRACE']
        raise Replay
      end
      if (request = Fiber.yield(proof))
        input.puts JSON.generate(request)
        input.flush
      else
        input.close
      end
    end

    # Undoing a structural edit can recover the original unlinked Wasm
    # and its proof. The pipeline still validates and links this package.
    def remember(output, identity)
      @identity = identity.dup
      @template = snapshot(output)
      @last_input = @last_output = nil
    end

    # Keep one redo alongside the initial image. Restoring the initial
    # graph leaves the last materialized revision intact in the compiler.
    # Save only its unlinked bytes, after the pipeline collected staged
    # file and predicate dependencies. Never keep a history of graphs.
    def remember_revision(output, identity, revision)
      @last_input = nil
      @last_output = snapshot(output, @last_output)
      @last_input = [identity.dup, JSON.generate(revision)]
    end

    def resume(output, identity, revision)
      raise Replay unless available?
      if revision.fetch(:records).empty? && @identity == identity
        return restore(output, @template)
      end
      if @last_input && @last_input.first == identity && @last_input.last == JSON.generate(revision)
        manifest = JSON.parse(@last_output.fetch('manifest.json'))
        manifest['analysis_instruction_visits'] = 0
        return restore(output, @last_output, manifest)
      end
      digest = identity.fetch('prepared')
      original = @identity.except('prepared') == identity.except('prepared')
      proof = @fiber.resume(revision.merge(output: output, sha256: digest, original: original))
      raise Replay unless available?
      return :generated unless proof
      # The worker proved that all paths return immediately to their
      # original cut. The module still describes this graph, but the input
      # digest, proof dependencies and replay work belong to this edit.
      raise Replay unless original
      manifest = JSON.parse(@template.fetch('manifest.json'))
      manifest['prepared_sha256'] = manifest['input_sha256'] = digest
      manifest['analysis_instruction_visits'] = proof.fetch('visits')
      inputs = proof.fetch('inputs')
      manifest['edit_integer_inputs'] = inputs unless inputs.empty?
      if (summary = manifest['pure_summaries'])
        summary.fetch('dependencies')['initialized_program_sha256'] = proof.fetch('program')
      end
      restore(output, @template, manifest)
    end

    def close
      @fiber.resume(nil) if available?
      @fiber = nil
      @last_input = @last_output = @identity = @template = nil
    end

    private

    def snapshot(output, buffers = nil)
      Dir.children(output).to_h do |name|
        bytes = File.open(File.join(output, name), 'rb') { |file| file.read(nil, buffers&.[](name)) }
        [name, bytes]
      end
    end

    def restore(output, files, manifest = nil)
      Dir.mkdir(output)
      files.each do |name, bytes|
        bytes = JSON.pretty_generate(manifest) if manifest && name == 'manifest.json'
        File.binwrite(File.join(output, name), bytes)
      end
      :restored
    end
  end
end
