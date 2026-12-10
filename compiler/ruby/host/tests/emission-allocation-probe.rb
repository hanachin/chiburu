# Read-only diagnostic: trace generator allocations without changing methods.
require 'zlib'
require_relative '../lowering'
snapshot_path, output = ARGV
snapshot = JSON.parse(Zlib::GzipReader.open(snapshot_path, &:read))
program = ChiburuPrototype::RubyIR::Program.new(snapshot)
lower = ChiburuPrototype::WasmLowering.lower(program, specialize: true,
  trim: false, reachability: false, retention_mode: 'all_saved',
  full_direct: true, full_retention: 'all_saved')
generator = lower.generator
rows = []
phase = nil
trace = TracePoint.new(:call) do |event|
  next unless event.self.equal?(generator) && event.method_id == :blob
  bytes = event.binding.local_variable_get(:bytes)
  rows << {phase: phase, address: generator.instance_variable_get(:@cursor),
    bytes: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes),
    callers: caller_locations(2, 8).map { |l| [l.path, l.lineno, l.base_label] }}
end
trace.enable do
  2.times do |i|
    phase = i + 1
    warn "emission #{phase}"
    generator.generate
  end
end
File.write(output, JSON.pretty_generate(rows) + "\n")
puts JSON.generate(rows.group_by { |row| row[:phase] }.transform_values do |group|
  {allocations: group.length, bytes: group.sum { |row| row[:bytes] }}
end)
