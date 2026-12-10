# frozen_string_literal: true
require_relative 'rbs_type_contracts'
require_relative 'receiver_dispatch_context'
module ChiburuPrototype
  # RBS bounds a value's type. A separate, source-bound consumer proof must
  # supply the invocation rule. No signature is an escape/identity proof.
  class RbsBlockSelfContracts
    def initialize(snapshot,types:)
      @snapshot=snapshot;@types=types;@receivers=ReceiverDispatchContext.new(snapshot)
    end
    def resolve(mapping:,positional_count:,lexical_self:,receiver_self:nil,effect: nil,invoked_self:nil)
      return unless %i[lexical receiver].include?(effect) && @receivers.metadata_complete?
      contract=@types.call_contract(mapping,positional_count:positional_count,block_presence:'known_non_nil',keywords:'none')
      bindings=contract.block_self_types
      return unless bindings
      actual=effect==:lexical ? lexical_self : invoked_self
      return unless actual.nil? || actual.is_a?(ReceiverDispatchContext::Bound)
      rows=bindings.map do |type|
        if type.nil?
          # Default block typing cannot identify a rebound receiver.
          return unless effect==:lexical && actual
          actual
        else
          declared=bound(type,receiver_self:receiver_self,mapping:mapping)
          return unless declared
          if actual
            # Avoid inventing an intersection or contradicting the already
            # proved runtime domain. A broader declaration keeps actual facts.
            a=receiver_roots(actual)
            b=receiver_roots(declared)
            return unless a && b && a.subset?(b)
            actual
          else
            declared
          end
        end
      end
      result=rows.reduce { |a,b|@receivers.union(a,b) }
      return unless result
      {'self_context'=>result,'declared_self_types'=>bindings.map { |t|t&.to_s },
        'invocation_rule'=>effect.to_s,'identity_preserved'=>effect==:lexical && !lexical_self.nil?,
        'type_only'=>actual.nil?,'effects_inferred_from_rbs'=>false,
        'mapping'=>mapping,'selection_authorized'=>false,'retention_authorized'=>false}
    rescue StandardError, SystemStackError
      nil
    end
    private
    def receiver_roots(context)
      anchors=@receivers.anchors(context)
      return if anchors.empty?
      @snapshot['classes'].keys.select do |root|
        chain=@receivers.send(:owner_closure,root)
        return unless chain
        anchors.any? { |anchor|chain.include?(anchor) }
      end.to_set
    end
    def bound(type,receiver_self:,mapping:)
      case type
      when RBS::Types::ClassInstance,RBS::Types::ClassSingleton
        name=type.name.to_s.delete_prefix('::')
        unless type.name.namespace.absolute?
          scope=mapping.split('#',2).first.delete_prefix('SingletonClass:').split('::')
          candidates=scope.length.downto(0).map { |n|(scope.take(n)+[name]).join('::') }
            .select { |candidate|@snapshot['classes'].key?(candidate) }.uniq
          # Ambiguous relative names need an explicit qualification. Do not
          # choose a convenient runtime constant in place of RBS resolution.
          return unless candidates.one?
          name=candidates.first
        end
        return unless @snapshot['classes'].key?(name)
        owner=type.is_a?(RBS::Types::ClassSingleton) ? "SingletonClass:#{name}" : name
        @receivers.for_mapping("#{owner}#_")
      when RBS::Types::Bases::Self
        receiver_self if receiver_self.is_a?(ReceiverDispatchContext::Bound)
      when RBS::Types::Union
        rows=type.types.map { |t|bound(t,receiver_self:receiver_self,mapping:mapping) }
        rows.reduce { |a,b|@receivers.union(a,b) } if rows.all? && rows.length.between?(1,16)
      end
    end
  end
end
