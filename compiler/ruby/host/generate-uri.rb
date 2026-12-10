require_relative 'generate'
c=ChiburuWIT::Contract.new(File.read(File.join(__dir__,'uri.wit')))
out=File.join(__dir__,'generated')
File.write(File.join(out,'uri.json'),JSON.pretty_generate(c.ir.merge('operations'=>c.operations))+"\n")
File.write(File.join(out,'uri.rbs'),ChiburuWIT.rbs(c))
# Runtime needs operation schemas only. Keep type catalogs and documentation
# in uri.json for build tools; do not ship duplicate catalogs to the Host.
File.write(File.join(out,'uri-binding.mjs'),"export const contract=#{JSON.generate('operations'=>c.operations)};\n")
