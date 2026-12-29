# frozen_string_literal: true
require 'zlib'

module ChiburuBuild
  # A changed request body can make an earlier autoload disappear, or
  # request a different one. Replay the analyzer from the first image and
  # advance ONLY on the same demand. Never guess the final set of loads.
  class EditCheckpoints
    class Invalid < StandardError; end
    Location = Data.define(:fields)

    def initialize(path)
      @path = path
      @images = []
      @loads = []
      @answers = {}
      @early = {}
    end

    attr_reader :literal_pools

    def store
      @template = @pools = @literal_pools = nil
      @images << Zlib::Deflate.deflate(File.binread(@path), Zlib::BEST_SPEED)
    end

    def request(request, discovery)
      if @cursor
        expected, previous, hints = @loads.fetch(@cursor) { raise Invalid }
        raise Invalid unless request == expected
        restore(@cursor + 1)
        return discovery == previous ? hints : {}
      end
      if discovery.is_a?(Hash)
        discovery.fetch('calls', []).each { |caller, callee| @early[caller] = @early[callee] = true }
      end
      hints = yield
      @loads << [request, discovery, hints]
      hints
    end

    def independent?(changes)
      changes.none? { |id, edit| @early[id] && !edit.is_a?(Location) }
    end

    def query(query)
      if @cursor && @cursor < @loads.size
        return @answers.fetch([@cursor, query]) { raise Invalid }
      end
      result = yield
      @answers[[@loads.size, query]] = result unless @cursor
      result
    end

    def complete!
      raise Invalid if @cursor && @cursor != @loads.size
      # Only the last demand image is hot. Retain its immutable JSON
      # fragments once, leaving intermediate autoload images compressed.
      prepare_template unless @template
      @cursor = nil
    end

    def start(changes, resume: false, added: [])
      @added = added
      @changes = changes
      restore(resume ? @loads.size : 0)
    end

    private

    def image(index)
      JSON.parse(Zlib::Inflate.inflate(@images.fetch(index)))
    end

    def prepare_template
      @template = image(-1)
      snapshot = @template.fetch('snapshot')
      records = snapshot.fetch('ireps')
      @pools = records.map { |row| row['pool'] }
      records.map! { |row| JSON::Fragment.new(JSON.generate(row)) }
      snapshot.each do |key, value|
        snapshot[key] = JSON::Fragment.new(JSON.generate(value)) unless key == 'ireps'
      end
      @images[-1] = nil
    end

    def restore(index)
      @cursor = index
      hot = @template && index == @images.size - 1
      data = hot ? @template.dup : image(index)
      snapshot = data.fetch('snapshot')
      records = snapshot.fetch('ireps')
      if hot
        records = records.dup
        data['snapshot'] = snapshot.merge('ireps' => records)
      end
      @literal_pools = hot ? @pools.dup : nil
      @changes.each do |id, edits|
        body = records.fetch(id) { raise Invalid }
        records[id] = body = JSON.parse(body.json) if hot
        raise Invalid unless body['id'] == id
        if edits.is_a?(Location)
          body.merge!(edits.fields)
          next
        end
        if edits.is_a?(Hash)
          raise Invalid unless edits['id'] == id
          records[id] = edits
          next
        end
        edits.each do |field, offset, before, after|
          entries = body.fetch(field)
          raise Invalid unless entries[offset] == before
          entries[offset] = after
        end
      end
      @added.each do |record|
        raise Invalid unless record['id'] == records.size
        records << record
      end
      if hot
        @changes.each_key { |id| @literal_pools[id] = records.fetch(id)['pool'] }
        @added.each { |row| @literal_pools << row['pool'] }
      end
      Pipeline.write(@path, JSON.generate(data)+"\n")
      {records: records.values_at(*@changes.keys), added: @added,
       locations: @changes.filter_map { |id, edit| id if edit.is_a?(Location) }}
    end
  end
end
