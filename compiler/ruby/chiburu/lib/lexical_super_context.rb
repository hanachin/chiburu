# frozen_string_literal: true
require 'set'
module ChiburuPrototype
  # Names of the physical defining activation, independent of receiver types.
  # Include alias spellings because Class#dup resets copied definition names.
  module LexicalSuperContext
    def self.normalize(names)
      return nil unless names.is_a?(Array) && !names.empty? && names.all? { |n| n.is_a?(String) && !n.empty? }
      names.uniq.sort.map { |n| n.dup.freeze }.freeze
    end

    def self.mapping_names(snapshot, entries, id, alias_pairs: nil)
      names=[]
      definitions=snapshot.fetch('method_definition_names',{}).merge(snapshot.fetch('saved_method_original_names',{}))
      aliases=snapshot.fetch('method_native_aliases',{})
      entries.select { |row| row['target_irep']==id }.each do |row|
        key=row['mapping']
        return nil unless key.is_a?(String) && key.include?('#')
        name=key.split('#',2).last
        original=definitions[key] || name
        return nil unless original.is_a?(String)
        names.concat([name,original])
        if aliases.key?(key)
          alias_name=aliases[key].is_a?(Hash) && aliases[key]['name']
          return nil unless alias_name.is_a?(String)
          names << alias_name
        end
      end
      return nil if names.empty?
      alias_pairs = self.alias_pairs(snapshot) if alias_pairs.nil?
      return nil unless alias_pairs.is_a?(Array)
      names=names.to_set
      loop do
        before=names.length
        alias_pairs.each { |pair| names.merge(pair) if pair.any? { |name| names.include?(name) } }
        break if before==names.length
      end
      normalize(names.to_a)
    rescue KeyError,TypeError
      nil
    end

    # Build once per analysis; request ALIAS spellings are finite in RITE.
    def self.alias_pairs(snapshot)
      pairs=[]
      snapshot.fetch('ireps',[]).each do |record|
        record.fetch('instructions',[]).each do |instruction|
          next unless instruction['op']=='ALIAS'
          pair=[]
          instruction.fetch('args',[]).first(2).each do |index|
            value=index.is_a?(Integer) && record.fetch('symbols',[])[index]
            return nil unless value.is_a?(String)
            pair << value
          end
          return nil unless pair.length==2
          pairs << pair
        end
      end
      pairs.freeze
    rescue KeyError,TypeError
      nil
    end

    def self.saved_names(object)
      return nil unless object['kind']=='Closure' && object['defined_super_method_entry'].is_a?(String)
      normalize([object['defined_super_method_name']])
    end
  end
end
