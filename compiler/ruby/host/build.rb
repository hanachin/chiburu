# frozen_string_literal: true
require 'fileutils'
require_relative '../capture/project_capture'
require_relative 'lowering'
require_relative 'regexp-core'
require_relative 'initialization'
entry,out,mode=ARGV
abort 'build.rb ENTRY OUTPUT_PREFIX [wit]' unless entry && out && (mode.nil? || mode=='wit')
rbs_paths=%w[generated/host.rbs generated/application.rbs generated/facades-analysis.rbs].map{|path|File.join(__dir__,path)}
ENV['CHIBURU_RBS_FILES']=JSON.generate((JSON.parse(ENV.fetch('CHIBURU_RBS_FILES','[]'))+rbs_paths).uniq)
capture=ChiburuPrototype::RubyIR::ProjectCapture.new.capture(File.expand_path(entry))
start=Process.clock_gettime(Process::CLOCK_MONOTONIC)
wat,report=ChiburuWIT.compile(capture.fetch('program'),app_rite:capture.fetch('rite'))
report['rbs']=rbs_paths.map{|path|{'path'=>path,'sha256'=>Digest::SHA256.file(path).hexdigest}}
mode='wit'
report['generation_seconds']=Process.clock_gettime(Process::CLOCK_MONOTONIC)-start
FileUtils.mkdir_p(File.dirname(out));File.write(out+'.wat',wat)
File.write(out+'.json',JSON.pretty_generate(report)+"\n")
puts JSON.generate(mode:mode,seconds:report['generation_seconds'],wat_bytes:wat.bytesize)
