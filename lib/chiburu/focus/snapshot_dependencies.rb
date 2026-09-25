# frozen_string_literal: true
require_relative '../features'
require_relative '../irep_id'
module FocusSnapshot
  def self.dependencies(state,irep_id_width: 8)
    sentinels=Chiburu::IrepId.sentinels(irep_id_width)
    roots=%w[op_object op_mixin op_sclass op_const_store op_string_mut]
    methods=state.select{|k,*|k==1}.group_by{|_,i,*|i}.values.map{|rows|rows.to_h{|_,_,f,v|[f,v]}}
    roots<<'op_attr' if methods.any?{|m|m.fetch(2,0)>=sentinels.fetch(:attr_write)}
    roots<<'op_alias' if methods.any?{|m|m.fetch(5,m[1])!=m[1]||m.fetch(6,m[3])!=m[3]}
    roots<<'op_collection_subclass' if state.any?{|k,i,f,v|k==2&&f==5&&v!=0}
    roots<<'op_native_methods' if state.any?{|k,i,f,v|k==1&&f==3&&v>=192}
    roots<<'op_module_root_mixins' if state.any?{|k,i,f,v|k==2&&f==2&&v!=0}
    if state.any?{|k,i,f,v|(k==6||k==11||k==15||k==17||((k==4||k==12)&&f==2))&&(v&7)==6&&v!=6}
      roots.concat(Chiburu::Features::ENUMERABLE)
      roots.concat(%w[chiburu_core_43 chiburu_core_44])
    end
    roots<<'op_array' if state.any?{|k,*|k==10 || k==11}
    roots<<'op_hash' if state.any?{|k,*|k==14 || k==15}
    roots.concat(%w[op_closure op_block_make]) if state.any?{|k,i,f,v|(k==15||k==17)&&(v&7)==3}
    roots.uniq!
    roots
  end
end
