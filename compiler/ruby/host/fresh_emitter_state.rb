# frozen_string_literal: true
require 'digest'
module ChiburuWIT
  # An in-process witness of the pristine generator's complete serializable
  # instance graph, including sharing and frozen flags. No state is restored
  # from Marshal: both generators are constructed by the trusted lowering.
  # Loaded code and semantic metadata are independently checked by Release.
  class FreshEmitterState
    class Rejected < StandardError; end
    attr_reader :digest, :field_names
    def self.state_digest(generator)
      serialized=Marshal.dump(generator)
      seen={};frozen_shape=[]
      visit=lambda do |value|
        return if value.nil? || value.equal?(true) || value.equal?(false) || value.is_a?(Integer) || value.is_a?(Float) || value.is_a?(Symbol)
        id=value.object_id;return if seen.key?(id)
        seen[id]=seen.length
        frozen_shape << [value.class.name,value.frozen?]
        return if value.is_a?(Module) # Method/source authority is checked separately.
        children=case value
        when Array then value
        when Hash then value.flat_map{|key,item|[key,item]}+[value.default]
        when Struct then value.to_a
        when Range then [value.begin,value.end]
        else []
        end
        children.each{|child|visit.call(child)}
        value.instance_variables.sort.each{|name|visit.call(value.instance_variable_get(name))}
      end
      visit.call(generator)
      Digest::SHA256.hexdigest(serialized+Marshal.dump(frozen_shape))
    end
    def initialize(generator)
      @generator_class=generator.class
      @digest=self.class.state_digest(generator).freeze
      @field_names=generator.instance_variables.map(&:to_s).sort.freeze
      @field_digests=@field_names.to_h{|name|[name,Digest::SHA256.hexdigest(Marshal.dump(generator.instance_variable_get(name)))]}.freeze
      freeze
    end
    def verify!(generator)
      raise Rejected,'fresh generator class differs' unless generator.class.equal?(@generator_class)
      unless self.class.state_digest(generator)==@digest
        changed=(@field_names|generator.instance_variables.map(&:to_s)).select do |name|
          @field_digests[name]!=Digest::SHA256.hexdigest(Marshal.dump(generator.instance_variable_get(name)))
        end
        detail=changed.empty? ? 'reference sharing or frozen flags' : changed.join(', ')
        raise Rejected,'fresh generator initial state differs: '+detail
      end
      {'applied'=>true,'initial_instance_graph_sha256'=>@digest,
       'initial_instance_fields'=>@field_names,'reference_sharing_and_frozen_flags_checked'=>true,
       'state_restored_from_serialization'=>false,
       'method'=>'fresh lowering from the same prepared Program; exact pristine instance-state match'}
    end
  end
end
