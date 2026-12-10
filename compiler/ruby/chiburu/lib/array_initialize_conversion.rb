# frozen_string_literal: true
require_relative 'native_instruction_tree_adapter'
module ChiburuPrototype
  module ArrayInitializeConversion
    LOCAL_INDEX = {self:0,name:1,argv:2,argc:3,parent:4,block:5,id:6,p:7,kind:8,init_value:9,v:10,s:11,t:12}.freeze

    def builtins_ir
      base = super
      locals=LOCAL_INDEX.to_h{|name,index|[index,name.to_s]}
      adapter=ModuleIR::NativeInstructionTreeAdapter
      base_records=base.empty? || base.first.is_a?(Hash) ? base : adapter.sequence(base,locals:locals)
      base_records=array_initialize_conversion_splice(base_records,locals)
      base_records+adapter.sequence(array_initialize_native_arm,locals:locals)
    end

    def array_initialize_conversion_splice(records,locals)
      adapter=ModuleIR::NativeInstructionTreeAdapter
      insertions={
        'vm_array_new'=>array_initialize_conversion_dispatch([ModuleIR::Instruction.new(:i32_const,arguments:[0]),ModuleIR::Instruction.new(:call,arguments:[ModuleIR::Ref.new(:function,'new_array')])],@symbol_ids.fetch('__array_initialize_convert'),locals),
        'vm_array_initialize'=>array_initialize_conversion_dispatch([ModuleIR::Instruction.new(:local_get,arguments:[0])],@symbol_ids.fetch('__array_initialize_convert'),locals)
      }
      expected={'vm_array_new'=>%w[argv argc block],
        'vm_array_initialize'=>%w[argv argc block self]}
      inserted=[]
      visit=nil
      visit=lambda do |nodes|
        nodes.each do |node|
          node['bodies']=node.fetch('bodies',[]).map{|body|visit.call(body)}
          node['children']=visit.call(node.fetch('children',[]))
        end
        index=0
        while index<nodes.length
          node=nodes[index]
          name=node['op']=='call' ? node.fetch('arguments',[]).first : nil
          count=expected[name]&.length
          actual=count && nodes[index-count,count]&.map do |item|
            item['op']=='local_get' ? item.fetch('arguments',[]).first : nil
          end
          if count && actual==expected[name] && nodes[index+1]&.fetch('op',nil)=='return' &&
              nodes[index+1].fetch('children',[]).empty? && !inserted.include?(name)
            nodes.insert(index-count,*insertions.fetch(name))
            inserted << name
            index+=insertions.fetch(name).length
          elsif node['op']=='return' && node.fetch('children',[]).length==1 &&
              node.fetch('children',[]).first['op']=='call' &&
              (name=node.fetch('children',[]).first.fetch('arguments',[]).first) && expected.key?(name) &&
              !inserted.include?(name) && node.fetch('children',[]).first.fetch('children',[]).map do |child|
              child['op']=='local_get' ? child.fetch('arguments',[]).first : nil
            end==expected[name]
            nodes.insert(index,*insertions.fetch(name))
            inserted << name
            index+=insertions.fetch(name).length
          end
          index+=1
        end
        nodes
      end
      visit.call(records)
    end

    def array_initialize_conversion_dispatch(receiver,selector,locals)
      i32=->(op,*args){ModuleIR::Instruction.new(op,arguments:args)}
      i64=->(op,*args){ModuleIR::Instruction.new(op,arguments:args)}
      get=->(name){i32.call(:local_get,LOCAL_INDEX.fetch(name))}
      c32=->(value){i32.call(:i32_const,value)}
      c64=->(value){i64.call(:i64_const,value)}
      call=->(name){i32.call(:call,ModuleIR::Ref.new(:function,name))}
      selected=[*c32.call(@symbol_ids.fetch('__array_initialize_convert_fill')),*c32.call(selector),*get.call(:argc),*c32.call(2),i32.call(:i32_eq),i32.call(:select)]
      dispatch=[*get.call(:argc),*c32.call(0),i32.call(:i32_gt_u),*get.call(:argc),*c32.call(2),i32.call(:i32_le_u),i32.call(:i32_and),
        ModuleIR::Instruction.new(:if,bodies:[[
          *get.call(:argv),i64.call(:i64_load,ModuleIR::Ref.new(:memory,'linear_memory'),0,8),*c64.call(7),i64.call(:i64_and),*c64.call(1),i64.call(:i64_ne),
          ModuleIR::Instruction.new(:if,bodies:[[*receiver,*selected,*get.call(:argv),*get.call(:argc),*get.call(:parent),*get.call(:block),call.call('vm_send'),i32.call(:return)]])
        ]])]
      ModuleIR::NativeInstructionTreeAdapter.sequence(dispatch,locals:locals)
    end

    def array_initialize_conversion_prefix
      i32=->(op,*args){ModuleIR::Instruction.new(op,arguments:args)}
      i64=->(op,*args){ModuleIR::Instruction.new(op,arguments:args)}
      local=->(index){i32.call(:local_get,LOCAL_INDEX.fetch(index))}
      c32=->(value){i32.call(:i32_const,value)}
      c64=->(value){i64.call(:i64_const,value)}
      call=->(name){i32.call(:call,ModuleIR::Ref.new(:function,name))}
      load64=->(address,offset=0){[address,i64.call(:i64_load,ModuleIR::Ref.new(:memory,'linear_memory'),offset,8)]}
      load32=->(address,offset=0){[address,i32.call(:i32_load,ModuleIR::Ref.new(:memory,'linear_memory'),offset,4)]}
      op=->(name,*nodes){nodes.flat_map{|node|node.is_a?(Array) ? node : [node]}+[i32.call(name)]}
      dispatch=->(receiver,selector){
        [
          *op.call(:i32_and,op.call(:i32_gt_u,local.call(:argc),c32.call(0)),op.call(:i32_le_u,local.call(:argc),c32.call(2))),
          ModuleIR::Instruction.new(:if,bodies:[[
            *load64.call(local.call(:argv)),c64.call(7),i64.call(:i64_and),c64.call(1),i64.call(:i64_ne),
            ModuleIR::Instruction.new(:if,bodies:[[
              *receiver,*c32.call(selector),*local.call(:argv),*local.call(:argc),*local.call(:parent),*local.call(:block),
              call.call('vm_send'),i32.call(:return)
            ]])
          ]])
        ]
      }
      new_selector=@symbol_ids.fetch('__array_initialize_convert')
      initialize_selector=@symbol_ids.fetch('__array_initialize_convert_fill')
      new_check=[
        *local.call(:name),*c32.call(@symbol_ids.fetch('new')),i32.call(:i32_eq),
        ModuleIR::Instruction.new(:if,bodies:[[
          *local.call(:kind),*c32.call(11),i32.call(:i32_eq),
          *load32.call(local.call(:p),32),*c32.call(array_class),call.call('vm_object_class_has_base'),i32.call(:i32_and),
          ModuleIR::Instruction.new(:if,bodies:[dispatch.call([*c32.call(0),call.call('new_array')],new_selector)])
        ]])
      ]
      initialize_check=[
        *local.call(:name),*c32.call(@symbol_ids.fetch('initialize')),i32.call(:i32_eq),
        ModuleIR::Instruction.new(:if,bodies:[[
          *local.call(:kind),*c32.call(2),i32.call(:i32_eq),
          ModuleIR::Instruction.new(:if,bodies:[dispatch.call(local.call(:self),initialize_selector)])
        ]])
      ]
      # The class-new case is guarded by vm_object_class_has_base so only
      # Array subclasses enter the conversion path.
      new_check+initialize_check
    end

    def array_initialize_native_arm
      return [] if @trim && !@dynamic_names && !@required_builtins.include?('__array_initialize_native')
      @emitted_builtins ||= []
      @emitted_builtins << '__array_initialize_native' unless @emitted_builtins.include?('__array_initialize_native')
      i32=->(op,*args){ModuleIR::Instruction.new(op,arguments:args)}
      i64=->(op,*args){ModuleIR::Instruction.new(op,arguments:args)}
      local=->(index){i32.call(:local_get,LOCAL_INDEX.fetch(index))}
      c32=->(value){i32.call(:i32_const,value)}
      c64=->(value){i64.call(:i64_const,value)}
      call=->(name){i32.call(:call,ModuleIR::Ref.new(:function,name))}
      load64=->(address,offset=0){[address,i64.call(:i64_load,ModuleIR::Ref.new(:memory,'linear_memory'),offset,8)]}
      nodes=[
        *local.call(:name),*c32.call(@symbol_ids.fetch('__array_initialize_native')),i32.call(:i32_eq),
        *local.call(:kind),*c32.call(2),i32.call(:i32_eq),i32.call(:i32_and),
        ModuleIR::Instruction.new(:if,bodies:[[
          *local.call(:p),i32.call(:i32_load,ModuleIR::Ref.new(:memory,'linear_memory'),4,4),*c32.call(1),i32.call(:i32_and),
          ModuleIR::Instruction.new(:if,bodies:[[*c32.call(1),*c32.call(frozen_error_class),call.call('vm_error'),*c64.call(0),i32.call(:return)]]),
          *local.call(:argc),*c32.call(1),i32.call(:i32_eq),
          ModuleIR::Instruction.new(:if,bodies:[[
            *load64.call(local.call(:argv)),call.call('vm_kind'),*c32.call(2),i32.call(:i32_eq),
            ModuleIR::Instruction.new(:if,bodies:[[
              *c32.call(ArrayOperations.change('replace')),*local.call(:self),*local.call(:argv),*local.call(:argc),
              call.call('vm_array_change'),i32.call(:return)
            ]])
          ]]),
          *local.call(:argv),*local.call(:argc),*local.call(:block),*local.call(:self),call.call('vm_array_initialize'),i32.call(:return)
        ]])
      ]
      nodes
    end

    def builtins
      wat = super
      convert = "(select #{sid('__array_initialize_convert_fill')} #{sid('__array_initialize_convert')} (i32.eq (local.get $argc) (i32.const 2)))"
      condition = '(i32.and (i32.gt_u (local.get $argc) (i32.const 0)) (i32.le_u (local.get $argc) (i32.const 2)))'
      # Load only after the arity guard; zero arguments have no argv storage.
      dispatch = ->(receiver) { "(if #{condition} (then (if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (then (return (call $vm_send #{receiver} #{convert} (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)))))))" }
      marker = '(return (call $vm_array_new (local.get $argv) (local.get $argc) (local.get $block)))'
      wat = wat.sub(marker, dispatch.call('(call $new_array (i32.const 0))') + marker)
      marker = '(return (call $vm_array_initialize (local.get $argv) (local.get $argc) (local.get $block) (local.get $self)))'
      wat = wat.sub(marker, dispatch.call('(local.get $self)') + marker)
      if !@trim || @dynamic_names || @required_builtins.include?('__array_initialize_native')
        @emitted_builtins << '__array_initialize_native'
        wat += <<~WAT
          (if (i32.and (i32.eq (local.get $name) #{sid('__array_initialize_native')}) (i32.eq (local.get $kind) (i32.const 2))) (then
           (if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0))))
           (if (i32.eq (local.get $argc) (i32.const 1)) (then
            (if (i32.eq (call $vm_kind (i64.load (local.get $argv))) (i32.const 2)) (then
             (return (call $vm_array_change (i32.const #{ArrayOperations.change('replace')}) (local.get $self) (local.get $argv) (local.get $argc)))))))
           (return (call $vm_array_initialize (local.get $argv) (local.get $argc) (local.get $block) (local.get $self)))))
        WAT
      end
      wat
    end
  end
  GenericGenerator.prepend(ArrayInitializeConversion)
end
