# frozen_string_literal: true
require_relative '../chiburu/lib/execution_compiler'

module ChiburuPrototype
  # The receiver/type predicates read the retained snapshot and current
  # generator policy. Evaluate them only at a matching rewrite site, with no
  # cached result across sites, generations, source changes or input changes.
  # Pinned source builders stay intact; the actual emitter uses this adapter.
  module CollectionRewriteIR
    def collection_ir_rewrite_base_nodes(nodes)
      index_set=%w[i32_const local_get local_get i64_load local_get i64_load call i64_const return].freeze
      multiply=%w[i32_const local_get local_get i64_load call i64_const return].freeze
      slice=%w[i32_const local_get local_get local_get call].freeze
      collection_rewrite_sequence(nodes,index_set,multiply,slice)
    end

    private

    def collection_rewrite_sequence(nodes,index_set,multiply,slice)
      return [] if nodes.empty?
      items=nodes.map do |node|
        node.merge('children'=>collection_rewrite_sequence(node.fetch('children',[]),index_set,multiply,slice),
          'bodies'=>node.fetch('bodies',[]).map{|body|collection_rewrite_sequence(body,index_set,multiply,slice)})
      end
      output=[];index=0
      while index<items.length
        if collection_rewrite_pattern?(items,index,index_set) && items[index+6]['arguments']==['index_set']
          output << collection_ir_call('vm_index_set_dispatch',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'))
          output << collection_ir_expr(:return)
          index+=9
        elsif collection_rewrite_pattern?(items,index,multiply) && items[index+4]['arguments']==['vm_int_multiply'] && !scalar_receiver_only?('*')
          output << collection_ir_call('vm_multiply_dispatch',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'))
          output << collection_ir_expr(:return)
          index+=7
        elsif collection_rewrite_pattern?(items,index,slice) && items[index+4]['arguments']==['vm_array_builtin'] && items[index]['arguments']==[3] && extended_indices?
          output << collection_ir_call('vm_array_slice',collection_ir_local('self'),collection_ir_local('argv'),collection_ir_local('argc'))
          index+=5
        else
          output << items[index]
          index+=1
        end
      end
      output
    end

    def collection_rewrite_pattern?(items,index,pattern)
      return false if index+pattern.length>items.length
      offset=0
      while offset<pattern.length
        return false unless items[index+offset]['op']==pattern[offset]
        offset+=1
      end
      true
    end
  end
  GenericGenerator.prepend(CollectionRewriteIR)
end
