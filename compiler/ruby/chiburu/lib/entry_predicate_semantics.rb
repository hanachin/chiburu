# frozen_string_literal: true
require_relative 'rbs_type_contracts'
require_relative 'private_rest_symbol_flow'
require_relative 'receiver_dispatch_context'
module ChiburuPrototype
  # Types and effects are separate premises. RBS supplies the scalar type;
  # the authenticated runtime and current lookup graph supply the operation.
  class EntryPredicateSemantics
    def initialize(snapshot, types: RbsTypeContracts.builtin)
      @s=snapshot; @types=types; @receivers=ReceiverDispatchContext.new(snapshot)
      @records=snapshot.fetch('ireps').to_h { |r| [r['id'],r] }; @cache={}
    end
    def array_query?(selector)
      memo([:array,selector]) do
        next false unless %w[size length empty?].include?(selector) &&
          typed?("Array##{selector}",0,selector=='empty?' ? :bool : :integer)
        owners=owners('Array')
        next false unless owners && clean?(owners,selector) &&
          PrivateRestSymbolFlow.readonly_array_call?(selector,@s,owners,@records)
        selector!='empty?' || integer_comparison?('==')
      end
    end
    def integer_comparison?(selector)
      memo([:integer,selector]) do
        next false unless %w[== < <= > >=].include?(selector) && typed?("Integer##{selector}",1,:bool)
        domain=owners('Integer')
        next false unless domain && clean?(domain,selector) && @s.dig('classes','Integer','builtin')==true &&
          @s['classes']['Integer'].fetch('prepends',[])==[]
        rows(domain,selector).all? do |table,key,id|
          # Integer's reviewed native barrier precedes its Comparable include.
          key=="Comparable##{selector}" && %w[methods core_methods].include?(table) && @s['core_methods'][key]==id
        end
      end
    end
    def block_not?(kind)
      memo([:not,kind]) do
        owner=kind==:nil_block ? 'NilClass' : kind==:proc_block ? 'Proc' : nil
        next false unless owner && typed?("#{owner}#!",0,:bool) && @s.dig('classes',owner,'builtin')==true
        domain=if owner=='Proc'
          @receivers.possible_lookup_owners(@receivers.for_mapping('Proc#!'))
        else
          owners(owner)
        end
        domain && clean?(domain,'!') && rows(domain,'!').empty?
      end
    end
    private
    def memo(key)
      return @cache[key] if @cache.key?(key)
      @cache[key]=yield == true
    rescue StandardError, SystemStackError
      @cache[key]=false
    end
    def owners(owner)
      @receivers.send(:owner_closure,owner) if @receivers.metadata_complete?
    end
    def rows(domain,selector)
      %w[methods core_methods method_native_aliases].flat_map do |table|
        value=@s.fetch(table,{})
        raise ArgumentError unless value.is_a?(Hash) && value.keys.all? { |k| k.is_a?(String) && k.include?('#') }
        value.filter_map { |key,id| [table,key,id] if domain.include?(key.split('#',2)[0]) && key.split('#',2)[1]==selector }
      end
    end
    def clean?(domain,selector)
      visibility=@s.fetch('method_visibility',{})
      return false unless visibility.is_a?(Hash) && visibility.keys.all? { |k|k.is_a?(String) }
      domain.all? do |owner|
        row=@s['classes'][owner]
        row.is_a?(Hash) && visibility.fetch("#{owner}##{selector}",'public')=='public' &&
          %w[undefined_methods removed_native_methods native_methods].all? do |field|
          names=row.fetch(field,[]); names.is_a?(Array) && !names.include?(selector)
        end
      end && @s.fetch('aot_lookup_methods',{}).keys.none? { |k| k.end_with?("##{selector}") && domain.include?(k.split('#',2)[0]) }
    end
    def typed?(mapping,count,kind)
      types=@types.methods[mapping]
      types && !types.empty? && types.all? do |mt|
        fn=mt.type
        mt.type_params.empty? && !mt.block && fn.required_positionals.length==count &&
          fn.required_positionals.all? { |p|p.type.is_a?(RBS::Types::Bases::Any) ||
            p.type.is_a?(RBS::Types::ClassInstance) && p.type.name.to_s.delete_prefix('::')=='Integer' && p.type.args.empty? } &&
          fn.optional_positionals.empty? && !fn.rest_positionals && fn.trailing_positionals.empty? &&
          fn.required_keywords.empty? && fn.optional_keywords.empty? && !fn.rest_keywords &&
          (kind==:bool ? fn.return_type.is_a?(RBS::Types::Bases::Bool) :
            fn.return_type.is_a?(RBS::Types::ClassInstance) && fn.return_type.name.to_s.delete_prefix('::')=='Integer' && fn.return_type.args.empty?)
      end
    end
  end
end
