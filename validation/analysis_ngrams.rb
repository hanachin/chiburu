# frozen_string_literal: true

require 'json'
require 'optparse'
require 'set'

module AnalysisNgrams
  BRANCHES = %w[JMP JMPIF JMPNOT JMPNIL JMPUW].freeze
  CONDITIONALS = %w[JMPIF JMPNOT JMPNIL].freeze
  REGISTER_PAIRS = %w[ADD SUB MUL DIV EQ LT LE GT GE GETIDX].freeze
  SPECIALIZED = %w[core_fixed core_operation aot_jump_target].freeze

  module_function

  def boundaries(record)
    rows = record.fetch('instructions')
    targets = record.fetch('catch_handlers', []).flat_map { |handler| handler.values_at('begin', 'end', 'target') }.to_set
    rows.each_with_index do |row, index|
      op = row.fetch('op')
      args = row.fetch('args', [])
      if BRANCHES.include?(op)
        offset = args.last
        offset -= 65_536 if offset >= 32_768
        after = rows[index + 1]&.fetch('pc') || record.fetch('ilen')
        targets.add(after + offset)
      elsif op == 'ENTER'
        optional = (args.fetch(0) >> 13) & 31
        rows.slice(index + 1, optional + 1).each { |target| targets.add(target.fetch('pc')) }
      end
    end
    targets
  end

  def normalize(record, row, registers, fields)
    return if SPECIALIZED.any? { |key| row[key] }

    op = row.fetch('op')
    a, b, c = row.fetch('args', [])
    slot = ->(index) { registers[index] ||= "r#{registers.size}" }
    symbol = ->(index) { record.fetch('symbols').fetch(index) }
    operands = case op
    when 'MOVE', 'GETIDX0'
      [slot.call(a), slot.call(b)]
    when 'GETIV', 'SETIV'
      field = symbol.call(b)
      field = fields[field] ||= "@f#{fields.size}" if field.start_with?('@')
      [slot.call(a), field]
    when 'GETCONST', 'GETMCNST', 'GETGV', 'GETCV', 'LOADSYM'
      [slot.call(a), symbol.call(b)]
    when 'LOADL', 'STRING', 'SYMBOL'
      [slot.call(a), record.fetch('pool').fetch(b)]
    when 'LOADI8', 'LOADINEG', 'LOADI16', 'LOADI32'
      [slot.call(a), b, c].compact
    when /\ALOAD(?:I_(?:_1|[0-7])|SELF|NIL|TRUE|FALSE)\z/, *CONDITIONALS, 'RETURN'
      [slot.call(a)]
    when 'GETUPVAR', 'ADDI', 'SUBI'
      [slot.call(a), b, c].compact
    when *REGISTER_PAIRS
      [slot.call(a), slot.call(a + 1)]
    when 'SEND0', 'SSEND0', 'SEND', 'SSEND'
      # Packed arguments, keyword pairs and explicit blocks need separate shapes.
      return if c && !c.between?(0, 14)

      [slot.call(a), symbol.call(b), *(1..(c || 0)).map { |offset| slot.call(a + offset) }]
    when 'NOP', 'RETSELF', 'RETNIL', 'RETTRUE', 'RETFALSE'
      []
    else
      return
    end
    [op, *operands]
  end

  def collect(record, visits, names, groups)
    rows = record.fetch('instructions')
    return if rows.any? { |row| row['aot_jump_target'] }

    cuts = boundaries(record)
    visits.each do |start, count|
      registers = {}
      fields = {}
      pattern = []
      rows.slice(start, 6).each_with_index do |row, offset|
        break if offset.positive? && cuts.include?(row.fetch('pc'))

        instruction = normalize(record, row, registers, fields)
        break unless instruction

        pattern += [instruction]
        if offset.positive?
          (groups[pattern] ||= []) << {
            irep: record.fetch('id'), method: names.first, index: start, pc: rows[start].fetch('pc'), visits: count
          }
        end
        break if CONDITIONALS.include?(instruction.first) || instruction.first.start_with?('RET')
      end
    end
  end

  def report(snapshot, profile, limit)
    names = Hash.new { |map, id| map[id] = [] }
    %w[methods core_methods].each { |table| snapshot.fetch(table, {}).each { |name, id| names[id] << name } }
    rows = profile.fetch('interpreted_sites')
    sites = rows.group_by { |row| row.fetch('irep') }
    records = snapshot.fetch('ireps').to_h { |record| [record.fetch('id'), record] }
    groups = {}
    opcode_pairs = Hash.new { |hash, pair| hash[pair] = [] }
    counts = Hash.new(0)
    sites.each do |id, entries|
      record = records[id]
      counts[:total] += entries.sum { |row| row.fetch('visits') }
      next unless record

      valid = entries.select { |row| row.fetch('index').between?(0, record.fetch('instructions').length - 1) }
      counts[:matched] += valid.sum { |row| row.fetch('visits') }
      visits = valid.to_h { |row| row.values_at('index', 'visits') }
      collect(record, visits, names[id], groups)
      collect_opcode_pairs(record, visits, names[id].first, opcode_pairs)
    end
    patterns = groups.map do |pattern, occurrences|
      visits = occurrences.sum { |site| site.fetch(:visits) }
      {pattern: pattern, score: visits * (pattern.length - 1), visits: visits,
       sites: occurrences.length, records: occurrences.map { |site| site.fetch(:irep) }.uniq.length,
       hottest: occurrences.sort_by { |site| [-site.fetch(:visits), site.fetch(:irep), site.fetch(:index)] }.first(5)}
    end.sort_by { |row| [-row.fetch(:score), -row.fetch(:sites)] }
    adjacent = opcode_pairs.map do |pair, occurrences|
      {opcodes: pair, visit_upper_bound: occurrences.sum { |row| row.fetch(:upper_bound) }, sites: occurrences.length,
       records: occurrences.map { |row| row.fetch(:irep) }.uniq.length,
       hottest: occurrences.sort_by { |row| [-row.fetch(:upper_bound), row.fetch(:irep), row.fetch(:index)] }.first(5)}
    end.sort_by { |row| [-row.fetch(:visit_upper_bound), -row.fetch(:records), row.fetch(:opcodes)] }
    {interpreted_visits: counts[:total], matched_visits: counts[:matched], patterns: patterns.first(limit),
     adjacent_opcode_candidates: adjacent.first(limit)}
  end

  def collect_opcode_pairs(record, visits, name, groups)
    rows = record.fetch('instructions')
    return if rows.any? { |row| row['aot_jump_target'] }

    cuts = boundaries(record)
    visits.each do |index, first_visits|
      next_visits = visits[index + 1]
      next unless next_visits

      first, second = rows[index, 2]
      next if cuts.include?(second.fetch('pc')) || first.fetch('op').start_with?('RET') ||
              %w[JMP JMPUW BREAK STOP].include?(first.fetch('op'))
      next if [first, second].any? { |row| SPECIALIZED.any? { |key| row[key] } }

      groups[[first.fetch('op'), second.fetch('op')]] << {
        irep: record.fetch('id'), method: name, index: index, upper_bound: [first_visits, next_visits].min
      }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  limit = 40
  options = OptionParser.new do |parser|
    parser.banner = 'Usage: ruby validation/analysis_ngrams.rb [--limit N] PREPARED_JSON PROFILE_JSON'
    parser.on('--limit N', Integer) { |value| limit = value }
  end
  options.parse!
  abort options.to_s unless ARGV.length == 2 && limit.positive?

  prepared, profile = ARGV.map { |path| JSON.parse(File.read(path)) }
  puts JSON.pretty_generate(AnalysisNgrams.report(prepared.fetch('snapshot', prepared), profile, limit))
end
