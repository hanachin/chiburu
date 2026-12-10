# frozen_string_literal: true
require_relative 'core_update'
require_relative '../chiburu/lib/ruby_reentry_contracts'
module ChiburuPrototype
  module RubyIR
    # Digests are content facts, not core authority. Cache only exact deeply
    # frozen dependency graphs, and discard the facts at the scope boundary.
    module CoreFingerprintFacts
      SLOT=:chiburu_core_fingerprint_facts
      class Scope
        def initialize
          @immutable={}.compare_by_identity
          @bodies={}.compare_by_identity
          @owned_body_memos={}.compare_by_identity
          @metadata={}.compare_by_identity
          @empty={}.freeze
        end
        def frozen_graph?(root)
          return @immutable[root] if @immutable.key?(root)
          pending=[root];seen={}.compare_by_identity
          until pending.empty?
            value=pending.pop
            next if seen.key?(value)
            seen[value]=true
            case value
            when Integer,Float,Symbol,TrueClass,FalseClass,NilClass
              next
            when String
              return @immutable[root]=false unless value.instance_of?(String) && value.frozen? && value.singleton_methods.empty?
            when Array
              return @immutable[root]=false unless value.instance_of?(Array) && value.frozen? && value.singleton_methods.empty?
              pending.concat(value)
            when Hash
              return @immutable[root]=false unless value.instance_of?(Hash) && value.frozen? && value.singleton_methods.empty? && value.default.nil? && value.default_proc.nil? && !value.compare_by_identity?
              value.each{|key,item|pending << key << item}
            else
              return @immutable[root]=false
            end
          end
          @immutable[root]=true
        end
        def body_memo(snapshot)
          return nil unless plain_snapshot?(snapshot)
          records=snapshot.fetch('ireps')
          return nil unless records.instance_of?(Array) && frozen_graph?(records)
          @bodies[records] ||= begin
            memo={}
            @owned_body_memos[memo]=true
            memo
          end
        end
        def owned_body_memo?(memo)
          @owned_body_memos.key?(memo)
        end
        def metadata_memo(snapshot)
          return nil unless plain_snapshot?(snapshot)
          records=snapshot.fetch('ireps')
          return nil unless records.instance_of?(Array) && frozen_graph?(records)
          maps=%w[irep_owners irep_nesting irep_ruby2_keywords].map{|name|snapshot.fetch(name,@empty)}
          return nil unless maps.all?{|map|map.instance_of?(Hash) && frozen_graph?(map)}
          tree=(@metadata[records] ||= {}.compare_by_identity)
          maps.each{|map|tree[map] ||= {}.compare_by_identity;tree=tree[map]}
          tree
        end
        private
        def plain_snapshot?(snapshot)
          snapshot.instance_of?(Hash) && snapshot.singleton_methods.empty?
        end
      end
      def self.current
        scope=Thread.current[SLOT]
        scope if scope.instance_of?(Scope)
      end
      def self.within
        prior=Thread.current[SLOT]
        return yield if prior.instance_of?(Scope)
        raise ArgumentError,'invalid core fingerprint fact scope' unless prior.nil?
        Thread.current[SLOT]=Scope.new
        begin
          yield
        ensure
          Thread.current[SLOT]=prior
        end
      end
      def self.binding
        [SLOT,self,Scope,Fingerprint,Authentication,Update]
      end
      module Fingerprint
        def fingerprint(snapshot,id,*memo)
          scope=CoreFingerprintFacts.current
          if memo.empty? && (facts=scope&.body_memo(snapshot))
            return super(snapshot,id,facts).freeze.dup
          end
          value=super(snapshot,id,*memo)
          value.freeze if memo.length==1 && scope&.owned_body_memo?(memo.first)
          value
        end
        def metadata_fingerprint(snapshot,id)
          facts=CoreFingerprintFacts.current&.metadata_memo(snapshot)
          return super unless facts
          return facts[id].dup if facts.key?(id)
          facts[id]=super.freeze
          facts[id].dup
        end
      end
      module Authentication
        def authenticate_current_core_snapshot(snapshot,mrbc:ENV['MRBC'])
          CoreFingerprintFacts.within{super}
        end
      end
      module Update
        def apply(program,mrbc:ENV['MRBC'])
          CoreFingerprintFacts.within{super}
        end
      end
    end
    CoreUpdate.singleton_class.prepend(CoreFingerprintFacts::Update)
  end
  CoreSemanticUpgrade.singleton_class.prepend(RubyIR::CoreFingerprintFacts::Fingerprint)
  RubyReentryContracts.singleton_class.prepend(RubyIR::CoreFingerprintFacts::Authentication)
end
