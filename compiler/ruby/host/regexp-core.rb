# frozen_string_literal: true
# Experimental entry installs this adapter; archived production sources stay intact.
require_relative '../chiburu/lib/core_library_source'
module ChiburuWIT
  module RegexpCoreSource
    REPLACEMENTS={
      "Host.read('regexp://metadata', [@source,@options])"=>'Host::Regexp.metadata_tuple(@source,@options)',
      "Host.read('regexp://match/data', [@source, @options, string, offset])"=>'Host::Regexp.search_spans(@source,@options,string,offset)',
      "Host.read('regexp://match', [@source, @options, string, pos])"=>'Host::Regexp.test(@source,@options,string,pos)'
    }.freeze
    def source
      text=super
      REPLACEMENTS.each do |before,after|
        raise 'Regexp core source contract changed' unless text.scan(before).length==1
        text=text.sub(before,after)
      end
      text
    end
  end
end
ChiburuPrototype::CoreLibrarySource.singleton_class.prepend(ChiburuWIT::RegexpCoreSource)
