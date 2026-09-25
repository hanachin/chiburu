# Baseline Time behavior uses mruby. Extra RFC3339 APIs use Ruby's time library.
require 'json'
require 'open3'
require 'rbconfig'
require 'tempfile'
require 'fileutils'
root=File.expand_path('..',__dir__)
rows=[]
cases={'time-parse'=>['UTC',[RbConfig.ruby,'-rtime']], 'time-tokyo'=>['Asia/Tokyo',[ENV.fetch('MRUBY','mruby')]], 'time-new-york'=>['America/New_York',[ENV.fetch('MRUBY','mruby')]]}
outputs=cases.keys.map { |name| File.join(root,'.build/vm',name+'.wasm') }
abort 'build failed' unless system(RbConfig.ruby,'-S','rake','-f',File.join(root,'Rakefile'),'chiburu:configure',*outputs)
cases.each do |name,(zone,reference)|
  stdout,stderr,status=Open3.capture3({'TZ'=>zone},*reference,File.join(root,'tests/vm',name+'.rb'))
  abort "reference failed #{name}: #{stdout}#{stderr}" unless status.success? && stdout.include?('CHIBURU_PROBE_PASS')
  Tempfile.create(['time-probe','.json']) do |file|
    file.write(JSON.generate([{file:name,bytecode:File.join(root,'.build/vm',name+'.mrb'),reference:'passed',timezone:zone}]));file.flush
    abort 'runner failed' unless system({'TZ'=>zone},ENV.fetch('NODE','node'),File.join(root,'lib/chiburu/probe-runner.mjs'),File.join(root,'.build/vm',name+'.wasm'),file.path)
    rows << JSON.parse(File.read(file.path)).first.reject { |key,_| key=='bytecode' }
  end
end
FileUtils.mkdir_p(File.join(root,'results'))
File.write(File.join(root,'results/time-regression.json'),JSON.pretty_generate(rows)+"\n")
puts JSON.generate(rows)
abort 'time regression failed' unless rows.all? { |r|r['status']=='passed' }
