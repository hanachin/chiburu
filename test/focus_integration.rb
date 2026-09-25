# frozen_string_literal: true
require 'fileutils'
require 'json'
require 'open3'
require 'digest'
root=File.expand_path('..',__dir__)
work=File.join(root,'.build/focus-integration-project')
FileUtils.mkdir_p([File.join(work,'app'),File.join(work,'tests'),File.join(work,'.build')])
%w[lib runtime sig].each{|dir|FileUtils.ln_sf(File.join(root,dir),File.join(work,dir))}
FileUtils.cp(File.join(root,'app/template.rb'),File.join(work,'app/template.rb'))
File.write(File.join(work,'Rakefile'),"require_relative 'lib/chiburu/tasks'\nChiburu::Tasks.new(root: __dir__)\n")
rows=[]
record=-> { File.write(File.join(root,'results/focus-integration-progress.json'),JSON.pretty_generate(rows)+"\n") }
build=lambda do |name,source,mode='auto',expect='specialized'|
  app=File.join(work,'app.rb');File.write(app,source) unless File.exist?(app)&&File.read(app)==source
  before=%w[app/app.mrb app/app.wasm].to_h{|p|[p,File.file?(File.join(work,p)) ? Digest::SHA256.file(File.join(work,p)).hexdigest : nil]}
  out,err,status=Open3.capture3({'CHIBURU_FOCUS'=>mode},'rake','build',chdir:work)
  File.write(File.join(work,name+'.log'),out+err)
  if expect=='failure'
    raise 'required build unexpectedly succeeded' if status.success?
    before.each{|p,h|raise 'failed build replaced published artifact' unless Digest::SHA256.file(File.join(work,p)).hexdigest==h}
    rows<<{name:name,status:'rejected',preserved_pair:true};record.call;next
  end
  raise "#{name}: #{err}" unless status.success?
  report=JSON.parse(File.read(File.join(work,'results/build.json')))
  raise "#{name}: wrong status #{report}" unless report.dig('focus_build','status')==expect
  if name=='standard'
    graph=report.fetch('focus_build').fetch('reachability')
    rows=graph.fetch('rows')
    names=rows.map{|row|row.fetch('name')}
    raise "standard reachability analysis not applied: #{graph}" unless graph['status']=='pruned' && graph.fetch('blockers').empty?
    %w[read write].each { |method| raise "missing Host primitive #{method}: #{graph}" unless names.include?(method) }
    %w[flush puts rewind].each { |method| raise "legacy Host method retained: #{graph}" if names.include?(method) }
    flags=report.fetch('focus_build').fetch('phase2_flags')
    raise 'plain snapshot unexpectedly kept op_attr' if flags.include?('op_attr')
    raise 'plain snapshot unexpectedly kept op_alias' if flags.include?('op_alias')
  elsif name=='late_definition'
    graph=report.fetch('focus_build').fetch('reachability')
    raise 'late definitions must retain all methods' unless graph['status']=='retained'&&graph['methods_before']==graph['methods_after']
  end
  rows<<{name:name,status:expect,wasm:report['wasm'],rite:report['rite'],reason:report.dig('focus_build','reason')}
  record.call
  puts JSON.generate(rows.last);STDOUT.flush
  report
end
standard=File.read(File.join(root,'app/template.rb'))
build.call('standard',standard)
system('node',File.join(root,'test/focus-http.mjs'),work,exception:true)
# Deleting a published half must reconstruct it from the recorded selected pair.
File.delete(File.join(work,'app/app.mrb'));build.call('missing_output',standard)
mtimes=%w[app/app.mrb app/app.wasm .build/focus-build.json].to_h{|p|[p,File.mtime(File.join(work,p))]}
build.call('cache',standard)
mtimes.each{|p,t|raise 'unchanged build was not cached' unless File.mtime(File.join(work,p))==t}
build.call('off',standard,'off','ordinary')
build.call('required',standard,'required')
fixture=File.read(File.join(root,'tests/focus-app.rb'))
build.call('http_fixture',fixture)
system('node',File.join(root,'test/focus-http.mjs'),work,exception:true)
heap="saved = []\n"+standard
build.call('heap_fallback',heap,'auto','fallback')
build.call('required_rejects_heap',heap,'required','failure')
output="puts 'before'\nChiburu.focus\nputs 'after'\n"
build.call('output_fallback',output,'auto','fallback')
check=lambda do |expected|
 out,err,status=Open3.capture3('node',File.join(root,'test/focus-output.mjs'),File.join(work,'app/app.wasm'),File.join(work,'app/app.mrb'))
 raise err unless status.success?
 raise out unless JSON.parse(out).fetch('output')==expected
end
check.call("before\nafter\n")
generic="n=7\nChiburu.focus\n3.times { n+=1 }\nputs n.to_s\n"
build.call('generic',generic);check.call("10\n")
snapshot_attr="class SnapshotProbe\n attr_accessor :value\nend\nChiburu.focus\np=SnapshotProbe.new\np.value=7\nputs p.value.to_s\n"
attr_report=build.call('snapshot_attr',snapshot_attr)
attr_flags=attr_report.fetch('focus_build').fetch('phase2_flags')
raise 'captured attr support missing' unless attr_flags.include?('op_attr')
check.call("7\n")
snapshot_alias="class SnapshotProbe\n def value; 7; end\n alias chosen value\nend\nChiburu.focus\nputs SnapshotProbe.new.chosen.to_s\n"
build.call('snapshot_alias',snapshot_alias,'auto','fallback');check.call("7\n")
symbols="class Probe\n def =~(other); true; end\n def chosen; 'chosen'; end\nend\ndef drive(&block); block.call(Probe.new); end\nprobe=Probe.new\nkey=:chosen\nChiburu.focus\nputs((probe !~ 'x').to_s)\nputs(drive(&key))\n"
# This full-API input exceeds the current capture feature layout; auto must
# preserve behavior through ordinary generation. Specialized Symbol resumption
# is covered separately by phase2-combined/check-callbacks.rb.
build.call('captured_symbol',symbols,'auto','fallback');check.call("false\nchosen\n")
# Definitions after the boundary remain valid: focus is not a frozen-world promise.
late="Chiburu.focus\nclass Late\n def answer; 42; end\nend\nputs Late.new.answer.to_s\n"
build.call('late_definition',late);check.call("42\n")
# An initialization that never reaches focus must return control to the build.
timeout_result=build.call('capture_timeout',"while true; end\nChiburu.focus\nputs 'unreachable'\n",'auto','fallback')
raise 'capture did not reach timeout guard' unless timeout_result.dig('focus_build','reason')=='initialization exceeded capture time limit'
legacy="class App\n def call(env); [200, {}, []]; end\nend\n$APP = App.new\n"
build.call('legacy',legacy,'auto','ordinary')
File.write(File.join(root,'results/focus-integration.json'),JSON.pretty_generate(passed:true,http_requests:32,rows:rows)+"\n")
