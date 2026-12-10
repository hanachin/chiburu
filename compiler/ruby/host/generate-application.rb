require_relative 'generate'
c=ChiburuWIT::Contract.new(File.read(File.join(__dir__,'application.wit')))
source="class Host\n class Rack\n  class ApplicationCodec\n"
source+="def self.decode(bytes); __wit_decode(bytes); end\n"
source+="def self.encode(value); __wit_encode(value); end\nend\nend\nend\n"
File.write(File.join(__dir__,'generated/application.rb'),source)
File.write(File.join(__dir__,'generated/application.rbs'),ChiburuWIT.application_rbs(c))
File.write(File.join(__dir__,'generated/application.json'),JSON.generate(c.ir.merge('operations'=>c.operations))+"\n")
