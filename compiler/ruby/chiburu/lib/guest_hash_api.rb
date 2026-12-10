# frozen_string_literal: true
module ChiburuPrototype
  class GuestVM
    alias_method :snapshot_before_hash_api, :snapshot
    def snapshot
      names=%w[dig key == eql? < <= > >= freeze frozen? deconstruct_keys __compact __delete __except __merge size length empty? key? has_key? include? member? value? has_value? keys values to_a to_h to_hash clear dup clone delete shift store default default= default_proc default_proc= replace merge merge! update compact compact! invert rehash values_at fetch fetch_values slice except assoc rassoc each each_pair each_key each_value select reject transform_keys transform_values select! reject! filter filter! delete_if keep_if transform_keys! transform_values! compact!]
      # Request-local Hash APIs need allocation facts even when no Hash was captured.
      # Shared names such as String#empty? alone must not select the Hash profile.
      if (@heap.values.any?{|o|o['kind']=='Hash'} || @rite.records.any?{|r|r[:symbols].include?('Hash') ||
          ((r[:symbols] & %w[fetch fetch_values key? has_key? value? has_value? keys values to_hash store default default= default_proc default_proc= merge merge! update invert rehash each_pair each_key each_value transform_keys transform_values transform_keys! transform_values! deconstruct_keys]).any? &&
           r[:instructions].any?{|i|%w[HASH HASHADD HASHCAT].include?(i[:op])})}) && @rite.records.any?{|r|(r[:symbols] & names).any? || r[:instructions].any?{|i|%w[EQ LT LE GT GE].include?(i[:op])}}
        @object_graph_used=true

      end
      native_blocks=@rite.records.any?{|r|r[:instructions].any?{|i|i[:op]=='SENDB' && names.include?(r[:symbols][i[:args][1]])}}
      closure_class_contract! if native_blocks
      data=snapshot_before_hash_api
      if native_blocks
        data['closure_codec']=ClosureValues::VERSION
        data['closure_contract']=ClosureValues.manifest(class_ids:ClosureValues::CLASS_IDS.to_h{|name,_|[name,@classes.fetch(name).fetch('id')]})
      end
      data
    end
  end
end
