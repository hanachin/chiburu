require_relative 'generate'
c=ChiburuWIT::Contract.new(File.read(File.join(__dir__,'regexp-bulk.wit')))
out=File.join(__dir__,'generated')
File.write(File.join(out,'regexp-bulk.json'),JSON.pretty_generate(c.ir.merge('operations'=>c.operations))+"\n")
File.write(File.join(out,'regexp-bulk.rbs'),ChiburuWIT.rbs(c))
File.write(File.join(out,'regexp-bulk-binding.mjs'),"export const contract=#{JSON.generate(c.ir.merge('operations'=>c.operations))};\n")
