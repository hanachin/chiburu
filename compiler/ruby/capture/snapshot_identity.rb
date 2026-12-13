# frozen_string_literal: true
require_relative 'initialization_image'
require_relative '../chiburu/lib/closure_snapshot'

module ChiburuPrototype
  module RubyIR
    module SnapshotIdentity
      def self.validate!(bytes, data)
        raise Unsupported,'saved graph source digest mismatch' unless data['source_digest']==Digest::SHA256.hexdigest(bytes)
        original=RuntimeImport.copy(RiteLite.new(bytes).records)
        if data['core_records_roots']
          # Standard-library and generated method records are appended. The
          # original app instruction stream remains byte-for-byte identifiable.
          valid=data['ireps'].length>=original.length && original.each_with_index.all? do |record,index|
            restored=data['ireps'][index].dup
            restored['children']=restored.fetch('children').select{|id|id<original.length}
            # Initialization eval appends a separately compiled IREP as a child
            # of its live caller. Ignore only that appended edge when proving
            # the captured application instructions still match their RITE.
            restored['rlen']=record['rlen']
            restored==record
          end
          raise Unsupported,'saved graph application RITE mismatch' unless valid
        else
          raise Unsupported,'saved graph RITE mismatch' unless data['ireps']==original
        end
        ClosureSnapshot.new(data)
        constants=data.fetch('scalar_constants',{})
        raise Unsupported,'invalid captured scalar constants' unless constants.is_a?(Hash) && constants.all?{|name,value|name.is_a?(String) && !data.fetch('classes').key?(name) && (value.nil? || value.equal?(true) || value.equal?(false))}
      end
    end
  end
end
