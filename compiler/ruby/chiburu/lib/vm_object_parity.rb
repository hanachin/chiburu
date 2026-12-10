# frozen_string_literal: true
require_relative "reflection_format_runtime"; require_relative "object_native_ir"; require_relative "object_builtin_native_ir"
module ChiburuPrototype
  # Mutable definition tables are request-local. Captured tables stay read-only.
  # Lookup preserves method owners so aliases and super retain their definition context.
  module VmObjectParity
    DEFINITION_OPS=%w[CLASS MODULE EXEC METHOD DEF TDEF SDEF ALIAS UNDEF SCLASS TCLASS SETCONST SETMCNST GETCV SETCV].freeze
    def initialize(snapshot, **options)
      snapshot=Marshal.load(Marshal.dump(snapshot))
      classes=snapshot.fetch('classes')
      %w[Module Method UnboundMethod].each do |name|
        classes[name] ||= {'id'=>classes.values.map{|c|c['id']}.max+1,'super'=>classes.fetch('Object')['id'],'builtin'=>true,'module'=>false}
      end
      classes['Class']['super']=classes['Module']['id']
      snapshot['ireps'][0]['symbols'] |= snapshot['objects'].select{|o|o['kind']=='Array'}.flat_map{|o|o.fetch('ivars',{}).keys}
      snapshot['ireps'][0]['symbols'] |= %w[method_missing const_missing initialize __ENCODING__ respond_to_missing? initialize_copy initialize_dup initialize_clone inherited included prepended extended method_added method_removed method_undefined singleton_method_added method public_method singleton_method instance_method call [] === owner receiver name arity parameters bind bind_call unbind source_location eql? == req opt rest keyreq key keyrest block raise fail class_variable_defined? class_variable_get class_variable_set class_variables remove_class_variable] + snapshot['ireps'].flat_map{|r|r.fetch('local_names',[]).compact}
      super(snapshot,**options)
    end
    def object_arity_runtime
      parts=['wrong number of arguments (given ', ', expected ', ')', '..', '+']
      texts=parts.map{|text|"(call $string_copy (i32.const #{blob(text.b)}) (i32.const #{text.bytesize}))"}
      <<~WAT
        (func $vm_object_arity_error (param $given i32) (param $minimum i32) (param $maximum i32) (result i64)
          (local $message i64) (local $expected i64)
          (local.set $expected (call $vm_scalar_text (call $vm_tag_int (i64.extend_i32_u (local.get $minimum)))))
          (if (i32.lt_s (local.get $maximum) (i32.const 0))
            (then (local.set $expected (call $string_concat (local.get $expected) #{texts[4]})))
            (else (if (i32.ne (local.get $minimum) (local.get $maximum))
              (then (local.set $expected (call $string_concat (call $string_concat (local.get $expected) #{texts[3]}) (call $vm_scalar_text (call $vm_tag_int (i64.extend_i32_u (local.get $maximum))))))))))
          (local.set $message (call $string_concat (call $string_concat (call $string_concat (call $string_concat #{texts[0]} (call $vm_scalar_text (call $vm_tag_int (i64.extend_i32_u (local.get $given))))) #{texts[1]}) (local.get $expected)) #{texts[2]}))
          (call $vm_exception_new (i32.const #{argument_error_class}) (local.get $message) (i32.const 1) (i64.const 0) (i64.const 0)))
      WAT
    end
    def object_native_arity(minimum,maximum)
      count='(call $vm_positional_count (local.get $argc))'
      "(if (i32.or (i32.lt_u #{count} (i32.const #{minimum})) (i32.gt_u #{count} (i32.const #{maximum}))) (then (return (i32.const 1) (call $vm_object_arity_error #{count} (i32.const #{minimum}) (i32.const #{maximum})) (i64.const 0)))) "
    end
    def object_method_equal_symbol = @symbol_ids.fetch('==')
    def object_method_eql_symbol = @symbol_ids.fetch('eql?')
    def object_global_presence
      @object_global_presence ||= blob(Array.new(@symbol_ids.values.max+1){|id|@snapshot.fetch('global_variables',{}).keys.any?{|name|@symbol_ids[name]==id} ? 1 : 0}.pack('C*'))
    end
    def object_global_names
      @symbol_ids.filter_map do |name,id|
        next unless name.start_with?('$')
        "(if (i32.load8_u (i32.const #{object_global_presence+id})) (then (drop (call $app_array_push (local.get $result) (i64.const #{(id<<3)|3})))))"
      end.join
    end
    def object_local_names
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        rows=@snapshot['ireps'].to_h{|record|[record['id'],record.fetch('local_names',[]).compact.map{|name|@symbol_ids.fetch(name)}]}
        table,count=object_reflection_list_table(rows)
        return <<~WAT
          (if (i32.lt_u (global.get $vm_object_current_irep) (i32.const #{count})) (then
            (local.set $p (i32.add (i32.const #{table}) (i32.mul (global.get $vm_object_current_irep) (i32.const 8))))
            (local.set $n (i32.load offset=4 (local.get $p))) (local.set $p (i32.load (local.get $p)))
            (block $names_done (loop $names
              (br_if $names_done (i32.ge_u (local.get $i) (local.get $n)))
              (drop (call $app_array_push (local.get $result) (i64.or (i64.shl (i64.extend_i32_u (i32.load (i32.add (local.get $p) (i32.mul (local.get $i) (i32.const 4))))) (i64.const 3)) (i64.const 3))))
              (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $names)))))
        WAT
      end
      @snapshot['ireps'].filter_map do |record|
        names=record.fetch('local_names',[]).compact
        next if names.empty?
        code=names.map{|name|"(drop (call $app_array_push (local.get $result) (i64.const #{(@symbol_ids.fetch(name)<<3)|3})))"}.join
        "(if (i32.eq (global.get $vm_object_current_irep) (i32.const #{record['id']})) (then #{code}))"
      end.join
    end
    def object_saved_nesting
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        rows=@snapshot.fetch('irep_nesting',{}).to_h{|id,names|[Integer(id),names.map{|name|cid(name)}]}
        table,count=object_reflection_list_table(rows)
        return <<~WAT
          (if (i32.lt_u (local.get $id) (i32.const #{count})) (then
            (local.set $p (i32.add (i32.const #{table}) (i32.mul (local.get $id) (i32.const 8))))
            (local.set $n (i32.load offset=4 (local.get $p))) (local.set $p (i32.load (local.get $p)))
            (if (local.get $p) (then
              (local.set $result (call $new_array (local.get $n)))
              (block $nesting_done (loop $nesting
                (br_if $nesting_done (i32.ge_u (local.get $i) (local.get $n)))
                (i64.store (i32.add (call $vm_array_data (local.get $result)) (i32.mul (local.get $i) (i32.const 8)))
                  (call $vm_class_value (i32.load (i32.add (local.get $p) (i32.mul (local.get $i) (i32.const 4))))))
                (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $nesting)))
              (return (local.get $result))))))
        WAT
      end
      @snapshot.fetch('irep_nesting',{}).map do |id,names|
        stores=names.each_with_index.map{|name,i|"(i64.store offset=#{i*8} (call $vm_array_data (local.get $result)) (call $vm_class_value (i32.const #{cid(name)})))"}.join
        "(if (i32.eq (local.get $id) (i32.const #{id})) (then (local.set $result (call $new_array (i32.const #{names.length}))) #{stores} (return (local.get $result))))"
      end.join
    end
    # Keep identity/order and distinguish a saved empty list from absent
    # metadata. Repeated immutable lists share bytes; callers return fresh
    # guest Arrays so mutations cannot affect another reflection result.
    def object_reflection_list_table(rows)
      count=(rows.keys.max || -1)+1
      lists={}
      entries=Array.new(count){[0,0]}
      rows.each do |id,values|
        bytes=values.pack('V*')
        lists[bytes] ||= blob(bytes)
        entries[id]=[lists.fetch(bytes),values.length]
      end
      [blob(entries.flatten.pack('V*')),count]
    end
    def object_array_index_symbol = @symbol_ids.fetch('[]')
    def object_next_class = @snapshot['classes'].values.map{|c|c['id']}.max+1
    def object_class = cid('Object')
    def class_class = cid('Class')
    def module_class = cid('Module').nonzero? || cid('Class')
    def object_saved_parent
      @snapshot['classes'].values.map{|c|"(if (i32.eq (local.get $class) (i32.const #{c['id']})) (then (return (i32.const #{c['super'] || 0}))))"}.join
    end
    def object_saved_class_flags
      @snapshot['classes'].map{|name,c|"(if (i32.eq (local.get $class) (i32.const #{c['id']})) (then (return (i32.const #{(c['module'] ? 1 : 0) | ((name.start_with?('SingletonClass:') || c['singleton_of']) ? 2 : 0)}))))"}.join
    end
    def object_saved_class_names
      @snapshot['classes'].filter_map do |name,c|
        display=c['display_name'] || (c['anonymous'] || c['removed_constant'] ? nil : name)
        id=display && @symbol_ids[display]
        id && "(if (i32.eq (local.get $class) (i32.const #{c['id']})) (then (return (i32.const #{id}))))"
      end.join
    end
    def object_saved_class_values
      @snapshot['objects'].filter_map{|o|next unless o['kind']=='ClassRef';"(if (i32.eq (local.get $class) (i32.const #{cid(o['name'])})) (then (return (i64.const #{@restored.offsets.fetch(o['id'])}))))"}.join
    end
    def object_saved_attachments
      @snapshot['classes'].filter_map do |_,klass|
        attached=klass['singleton_of'];next unless attached
        value=attached.is_a?(String) ? "(call $vm_class_value (i32.const #{cid(attached)}))" : "(i64.const #{@restored.value_number(attached)})"
        "(if (i32.eq (local.get $class) (i32.const #{klass['id']})) (then (return #{value})))"
      end.join
    end
    def object_saved_singletons
      by_class=@snapshot['classes'].filter_map do |_,c|
        name=c['singleton_class'];next unless name && cid(name)>0
        "(if (i32.eq (call $vm_kind (local.get $value)) (i32.const 11)) (then (if (i32.eq (i32.load offset=32 (i32.wrap_i64 (local.get $value))) (i32.const #{c['id']})) (then (return (i32.const #{cid(name)}))))))"
      end
      by_object=@snapshot['objects'].filter_map do |o|
        name=o['singleton_class'];next unless name && cid(name)>0
        "(if (i64.eq (local.get $value) (i64.const #{@restored.offsets.fetch(o['id'])})) (then (return (i32.const #{cid(name)}))))"
      end
      (by_class+by_object).join
    end
    def object_saved_mixins
      @snapshot['classes'].flat_map do |_,c|
        %w[prepends includes].flat_map do |kind|
          Array(c[kind]).filter_map do |name|
            next unless cid(name)>0
            "(if (i32.and (i32.eq (local.get $class) (i32.const #{c['id']})) (i32.eq (local.get $prepend) (i32.const #{kind=='prepends' ? 1 : 0}))) (then (local.set $id (call $vm_object_lookup (i32.const #{cid(name)}) (local.get $name) (i32.add (local.get $depth) (i32.const 1)))) (if (i32.ne (local.get $id) (i32.const -1)) (then (return (local.get $id))))))"
          end
        end
      end.join
    end
    def object_saved_ancestor_mixins
      @snapshot['classes'].flat_map do |_,c|
        %w[prepends includes].flat_map do |kind|
          Array(c[kind]).filter_map do |name|
            next unless cid(name)>0
            "(if (i32.and (i32.eq (local.get $class) (i32.const #{c['id']})) (i32.eq (local.get $prepend) (i32.const #{kind=='prepends' ? 1 : 0}))) (then (call $vm_object_append_ancestors (i32.const #{cid(name)}) (local.get $result) (i32.add (local.get $depth) (i32.const 1)) (local.get $start))))"
          end
        end
      end.join
    end
    def object_saved_subclasses
      @snapshot['classes'].filter_map do |_,c|
        next if c['module'] || c['singleton_of'] || !c['super']
        "(if (i32.eq (local.get $class) (i32.const #{c['super']})) (then (drop (call $app_array_push (local.get $result) (call $vm_class_value (i32.const #{c['id']}))))))"
      end.join
    end
    def object_saved_visibility
      if ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1'
        layout=object_method_lookup_layout;rows=layout.fetch(:rows);directory=layout.fetch(:directory);count=layout.fetch(:class_count)
        return "(if (i32.lt_u (local.get $owner) (i32.const #{count})) (then (local.set $dir (i32.add (i32.const #{directory}) (i32.mul (local.get $owner) (i32.const 8)))) (local.set $start (i32.load (local.get $dir))) (local.set $hi (i32.add (local.get $start) (i32.load offset=4 (local.get $dir)))) (local.set $lo (local.get $start)) (block $visibility_search_done (loop $visibility_search (br_if $visibility_search_done (i32.ge_u (local.get $lo) (local.get $hi))) (local.set $mid (i32.shr_u (i32.add (local.get $lo) (local.get $hi)) (i32.const 1))) (local.set $p (i32.add (i32.const #{rows}) (i32.mul (local.get $mid) (i32.const 24)))) (if (i32.lt_u (i32.load (local.get $p)) (local.get $name)) (then (local.set $lo (i32.add (local.get $mid) (i32.const 1)))) (else (local.set $hi (local.get $mid)))) (br $visibility_search))) (if (i32.lt_u (local.get $lo) (i32.add (local.get $start) (i32.load offset=4 (local.get $dir)))) (then (local.set $p (i32.add (i32.const #{rows}) (i32.mul (local.get $lo) (i32.const 24)))) (if (i32.eq (i32.load (local.get $p)) (local.get $name)) (then (return (i32.shr_u (i32.load offset=20 (local.get $p)) (i32.const 8)))))))))"
      end
      @snapshot.fetch('method_visibility',{}).filter_map do |key,visibility|
        owner,name=key.split('#',2);next unless @symbol_ids[name]
        "(if (i32.and (i32.eq (local.get $owner) (i32.const #{cid(owner)})) (i32.eq (local.get $name) #{sid(name)})) (then (return (i32.const #{visibility=='private' ? 1 : visibility=='protected' ? 2 : 0}))))"
      end.join
    end
    def object_saved_visibility_locals
      ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1' ? '(local $dir i32) (local $start i32) (local $lo i32) (local $hi i32) (local $mid i32)' : ''
    end
    def object_saved_method_runtime
      return '' unless ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1'
      layout=object_method_lookup_layout
      row_pointer=layout.fetch(:rows);directory_pointer=layout.fetch(:directory);class_count=layout.fetch(:class_count)
      <<~WAT
        (global $vm_object_saved_method_rows i32 (i32.const #{row_pointer}))
        (global $vm_object_saved_method_directory i32 (i32.const #{directory_pointer}))
        (global $vm_object_saved_method_class_count i32 (i32.const #{class_count}))
        (func $vm_object_saved_method_lookup (param $class i32) (param $name i32) (result i32)
          (local $dir i32) (local $start i32) (local $end i32) (local $lo i32) (local $hi i32) (local $mid i32) (local $p i32) (local $flags i32)
          (if (i32.ge_u (local.get $class) (global.get $vm_object_saved_method_class_count)) (then (return (i32.const -1))))
          (local.set $dir (i32.add (global.get $vm_object_saved_method_directory) (i32.mul (local.get $class) (i32.const 8))))
          (local.set $start (i32.load (local.get $dir))) (local.set $end (i32.add (local.get $start) (i32.load offset=4 (local.get $dir))))
          (local.set $lo (local.get $start)) (local.set $hi (local.get $end))
          (block $method_search_done (loop $method_search
            (br_if $method_search_done (i32.ge_u (local.get $lo) (local.get $hi)))
            (local.set $mid (i32.shr_u (i32.add (local.get $lo) (local.get $hi)) (i32.const 1)))
            (local.set $p (i32.add (global.get $vm_object_saved_method_rows) (i32.mul (local.get $mid) (i32.const 24))))
            (if (i32.lt_u (i32.load (local.get $p)) (local.get $name)) (then (local.set $lo (i32.add (local.get $mid) (i32.const 1)))) (else (local.set $hi (local.get $mid))))
            (br $method_search)))
          (if (i32.lt_u (local.get $lo) (local.get $end)) (then
            (local.set $p (i32.add (global.get $vm_object_saved_method_rows) (i32.mul (local.get $lo) (i32.const 24))))
            (if (i32.eq (i32.load (local.get $p)) (local.get $name)) (then
              (local.set $flags (i32.and (i32.load offset=20 (local.get $p)) (i32.const 255)))
              (if (i32.and (local.get $flags) (i32.const 1)) (then (return (i32.const -2))))
              (if (i32.and (local.get $flags) (i32.const 2)) (then (global.set $vm_found_name (i32.load offset=16 (local.get $p))) (return (i32.const -3))))
              (if (i32.and (local.get $flags) (i32.const 4)) (then (global.set $vm_found_body (i64.load offset=8 (local.get $p)))))
              (if (i32.load offset=16 (local.get $p)) (then (global.set $vm_found_name (i32.load offset=16 (local.get $p)))))
              (return (i32.load offset=4 (local.get $p)))))))
          (i32.const -1))
      WAT
    end
    def object_method_lookup_layout
      return @object_method_lookup_layout if @object_method_lookup_layout
      combined={}
      methods=@active_methods.each do |key,id|
        owner,name=key.split('#',2);next unless name && @symbol_ids[name]
        row=(combined[[cid(owner),@symbol_ids.fetch(name)]] ||= {id:-1,body:0,original:0,visibility:0,visibility_seen:false,flags:0})
        row[:id]=id if row[:id]==-1
      end
      @snapshot.fetch('method_closures',{}).each do |key,value|
        owner,name=key.split('#',2);next unless name && @symbol_ids[name]
        bits=begin;@restored.value_number(value);rescue StandardError;next;end
        row=(combined[[cid(owner),@symbol_ids.fetch(name)]] ||= {id:-1,body:0,original:0,visibility:0,visibility_seen:false,flags:0})
        row[:body]=bits;row[:flags]|=4
      end
      @snapshot.fetch('method_native_aliases',{}).each do |key,value|
        owner,name=key.split('#',2);next unless name && value['name'] && @symbol_ids[name] && @symbol_ids[value['name']]
        row=(combined[[cid(owner),@symbol_ids.fetch(name)]] ||= {id:-1,body:0,original:0,visibility:0,visibility_seen:false,flags:0})
        row[:native_original] ||= @symbol_ids.fetch(value['name']);row[:flags]|=2
      end
      definition_names=@snapshot.fetch('method_definition_names',{}).merge(@snapshot.fetch('saved_method_original_names',{}))
      definition_names.each do |key,original|
        owner,name=key.split('#',2);next unless name && @symbol_ids[name] && @symbol_ids[original]
        row=(combined[[cid(owner),@symbol_ids.fetch(name)]] ||= {id:-1,body:0,original:0,visibility:0,visibility_seen:false,flags:0})
        row[:original]=@symbol_ids.fetch(original)
      end
      @snapshot.fetch('method_visibility',{}).each do |key,value|
        owner,name=key.split('#',2);next unless name && @symbol_ids[name]
        row=(combined[[cid(owner),@symbol_ids.fetch(name)]] ||= {id:-1,body:0,original:0,visibility:0,visibility_seen:false,flags:0})
        unless row[:visibility_seen]
          row[:visibility]=value=='private' ? 1 : value=='protected' ? 2 : 0
          row[:visibility_seen]=true
        end
      end
      @snapshot['classes'].each do |owner,klass|
        Array(klass['undefined_methods']).each do |name|
          next unless @symbol_ids[name]
          row=(combined[[klass['id'],@symbol_ids.fetch(name)]] ||= {id:-1,body:0,original:0,visibility:0,visibility_seen:false,flags:0})
          row[:flags]|=1
        end
      end
      grouped=combined.sort_by{|(owner,name),_|[owner,name]}.group_by{|(owner,_),_|owner}
      class_count=([@snapshot['classes'].values.map{|klass|klass['id']}.max || 0,grouped.keys.max || 0].max)+1
      rows=[];directory=Array.new(class_count){[0,0]}
      grouped.each do |owner,entries|
        start=rows.length
        entries.each do |((_key_owner,name),entry)|
          alias_name=entry[:native_original] || entry[:original]
          rows<<[name,entry[:id],entry[:body],alias_name || 0,(entry[:visibility]<<8)|entry[:flags]].pack('Vl<Q<V2')
        end
        directory[owner]=[start,rows.length-start] if owner>=0 && owner<class_count
      end
      @object_method_lookup_layout={rows:blob(rows.join),directory:blob(directory.flatten.pack('V*')),class_count:class_count}
    end
    def object_saved_method_metadata_search
      if ENV.fetch('CHIBURU_METHOD_LOOKUP_TABLES','0')=='1'
        '(local.set $id (call $vm_object_saved_method_lookup (local.get $class) (local.get $name))) (if (i32.ne (local.get $id) (i32.const -1)) (then (return (local.get $id))))'
      else
        object_saved_undefined+object_saved_native_aliases+object_saved_method_closures+
          "(block $done (loop $find (br_if $done (i32.ge_u (local.get $i) (i32.const #{method_count}))) (local.set $p (i32.add (i32.const #{method_table}) (i32.mul (local.get $i) (i32.const 12)))) (if (i32.and (i32.eq (i32.load (local.get $p)) (local.get $class)) (i32.eq (i32.load offset=4 (local.get $p)) (local.get $name))) (then (return (i32.load offset=8 (local.get $p))))) (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $find)))"
      end
    end
    def object_saved_undefined
      @snapshot['classes'].flat_map do |_,c|
        Array(c['undefined_methods']).filter_map{|name|next unless @symbol_ids[name];"(if (i32.and (i32.eq (local.get $class) (i32.const #{c['id']})) (i32.eq (local.get $name) #{sid(name)})) (then (return (i32.const -2))))"}
      end.join
    end
    def object_native_barriers
      owners={
        'Object'=>%w[inspect to_s == equal? eql? hash class freeze frozen? nil? is_a? kind_of? instance_of? respond_to? send __send__ public_send instance_variable_get instance_variable_set instance_variables instance_variable_defined? object_id __id__],
        'Range'=>%w[initialize_copy],
        'Class'=>%w[new superclass allocate name],
        'Method'=>%w[call [] == eql? owner receiver name arity parameters unbind super_method to_proc],
        'UnboundMethod'=>%w[== eql? owner name arity parameters bind bind_call super_method],
        'Integer'=>%w[+ - * / % modulo < <= > >= <=> == != eql? === hash abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round & | ^ ~ << >> to_s inspect **],
        'Float'=>%w[+ - * / % modulo < <= > >= <=> == != eql? === hash abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round finite? infinite? nan? to_s inspect **],
        'String'=>%w[== eql? hash <=> to_s to_str encode!],
        'Symbol'=>%w[== eql? hash <=> to_s inspect to_sym],
        'Array'=>%w[== eql? hash length size empty? first last to_s], 'Hash'=>%w[== eql? hash has_key? key? include? member? length size empty? keys values each each_pair each_key each_value [] []= default to_s],
        'NilClass'=>%w[== eql? hash to_s], 'TrueClass'=>%w[== eql? hash to_s], 'FalseClass'=>%w[== eql? hash to_s]
      }
      owners.flat_map do |owner,names|
        next [] unless @snapshot['classes'].key?(owner)
        names.filter_map do |name|
          next unless @symbol_ids[name]
          visibility=owner=='Range' && name=='initialize_copy' ? '(global.set $vm_found_visibility (i32.const 1)) ' : ''
          "(if (i32.and (i32.eq (local.get $class) (i32.const #{cid(owner)})) (i32.eq (local.get $name) #{sid(name)})) (then #{visibility}(global.set $vm_found_owner (local.get $class)) (global.set $vm_found_name (local.get $name)) (global.set $vm_found_body (i64.const 0)) (return (i32.const -3))))"
        end
      end.join
    end
    def object_saved_native_aliases
      @snapshot.fetch('method_native_aliases',{}).filter_map do |key,value|
        owner,name=key.split('#',2);next unless @symbol_ids[name] && @symbol_ids[value['name']]
        "(if (i32.and (i32.eq (local.get $class) (i32.const #{cid(owner)})) (i32.eq (local.get $name) #{sid(name)})) (then (global.set $vm_found_name #{sid(value['name'])}) (return (i32.const -3))))"
      end.join
    end
    def object_saved_method_closures
      closures=@snapshot.fetch('method_closures',{}).filter_map do |key,value|
        owner,name=key.split('#',2);next unless @symbol_ids[name]
        begin;bits=@restored.value_number(value);rescue StandardError;next;end
        "(if (i32.and (i32.eq (local.get $class) (i32.const #{cid(owner)})) (i32.eq (local.get $name) #{sid(name)})) (then (global.set $vm_found_body (i64.const #{bits}))))"
      end
      aliases=@snapshot.fetch('method_definition_names',{}).merge(@snapshot.fetch('saved_method_original_names',{})).filter_map do |key,original|
        owner,name=key.split('#',2);next unless @symbol_ids[name] && @symbol_ids[original]
        "(if (i32.and (i32.eq (local.get $class) (i32.const #{cid(owner)})) (i32.eq (local.get $name) #{sid(name)})) (then (global.set $vm_found_name #{sid(original)})))"
      end
      (closures+aliases).join
    end
    # Snapshot methods live in the immutable method table rather than the
    # request-local method list. A copied runtime class needs its own entries
    # so inherited lookup does not fall back to the source class or miss a
    # lowered/saved alias selector entirely.
    def object_copy_saved_methods
      rows=@active_methods.filter_map do |key,id|
        owner,name=key.split('#',2)
        next unless name && cid(owner)>0 && @symbol_ids[name]
        body=begin
          value=@snapshot.fetch('method_closures',{})[key]
          value ? @restored.value_number(value) : 0
        rescue StandardError
          0
        end
        visibility=@snapshot.fetch('method_visibility',{}).fetch(key,'public')
        visibility_code=visibility=='private' ? 1 : visibility=='protected' ? 2 : 0
        [cid(owner),@symbol_ids.fetch(name),id,body & 0xffff_ffff_ffff_ffff,visibility_code].pack('V3Q<V')
      end
      return '' if rows.empty?
      table=blob(rows.join)
      <<~WAT
        (local.set $i (i32.const 0))
        (block $saved_done (loop $saved
          (br_if $saved_done (i32.ge_u (local.get $i) (i32.const #{rows.length})))
          (local.set $p (i32.add (i32.const #{table}) (i32.mul (local.get $i) (i32.const 24))))
          (if (i32.eq (local.get $source) (i32.load (local.get $p))) (then
            (local.set $q (call $alloc (i32.const 32)))
            (i32.store (local.get $q) (global.get $vm_object_methods))
            (i32.store offset=4 (local.get $q) (local.get $target))
            (i32.store offset=8 (local.get $q) (i32.load offset=4 (local.get $p)))
            (i32.store offset=12 (local.get $q) (i32.load offset=8 (local.get $p)))
            (i64.store offset=16 (local.get $q) (i64.load offset=12 (local.get $p)))
            (i32.store offset=24 (local.get $q) (local.get $target))
            (i32.store offset=28 (local.get $q) (i32.load offset=4 (local.get $p)))
            (global.set $vm_object_methods (local.get $q))
            (call $vm_object_store_visibility (local.get $target) (i32.load offset=4 (local.get $p)) (i32.load offset=20 (local.get $p)))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $saved)))
      WAT
    end
    def object_saved_lexical_owners
      owners=@snapshot.fetch('irep_owners',{}).dup
      @snapshot['objects'].select{|o|o['kind']=='Closure'}.each do |o|
        saved=@snapshot['objects'].find{|v|v['id']==o.dig('self','ref')}
        owners[o['irep'].to_s] ||= saved['name'] if saved && saved['kind']=='ClassRef'
      end
      if ENV.fetch('CHIBURU_REFLECTION_NAME_TABLES','0')=='1'
        count=([@snapshot['ireps'].map{|r|r['id']}.max || -1,*owners.keys.map{|id|Integer(id)}.select{|id|id>=0}].max || -1)+1
        values=Array.new(count,0)
        owners.each do |id,name|
          index=Integer(id);owner=cid(name)
          values[index]=owner if index>=0 && index<count && owner>0
        end
        table=blob(values.pack('V*'))
        slot="(i32.add (i32.const #{table}) (i32.mul (local.get $id) (i32.const 4)))"
        return "(if (i32.lt_u (local.get $id) (i32.const #{count})) (then (if (i32.load #{slot}) (then (return (i32.load #{slot}))))))"
      end
      owners.filter_map{|id,name|next unless cid(name)>0;"(if (i32.eq (local.get $id) (i32.const #{id})) (then (return (i32.const #{cid(name)}))))"}.join
    end
    def object_saved_lexical_class_owner
      @snapshot['classes'].filter_map do |name,klass|
        next unless name.include?('::') && !name.start_with?('SingletonClass:')
        parent=name.rpartition('::').first
        next unless cid(parent)>0
        "(if (i32.eq (local.get $class) (i32.const #{klass['id']})) (then (return (i32.const #{cid(parent)}))))"
      end.join
    end
    def object_saved_class_ivars
      arrays=@snapshot['objects'].select{|o|o['kind']=='Array'}.flat_map do |o|
        o.fetch('ivars',{}).map do |name,value|
          bits=@restored.value_number(value)
          "(if (i32.and (i64.eq (local.get $self) (i64.const #{@restored.offsets.fetch(o['id'])})) (i32.eq (local.get $name) #{sid(name)})) (then (local.set $found (i32.const 1)) (local.set $old (i64.const #{bits}))))"
        end
      end.join
      arrays+@snapshot['classes'].flat_map do |_,klass|
        klass.fetch('ivars',{}).filter_map do |name,value|
          next unless @symbol_ids[name]
          begin;bits=@restored.value_number(value);rescue StandardError;next;end
          "(if (i32.eq (call $vm_kind (local.get $self)) (i32.const 11)) (then (if (i32.and (i32.eq (i32.load offset=32 (i32.wrap_i64 (local.get $self))) (i32.const #{klass['id']})) (i32.eq (local.get $name) #{sid(name)})) (then (local.set $found (i32.const 1)) (local.set $old (i64.const #{bits}))))))"
        end
      end.join
    end
    def object_inherited_symbol = @symbol_ids.fetch('inherited')
    def object_method_added_symbol = @symbol_ids.fetch('method_added')
    def object_method_removed_symbol = @symbol_ids.fetch('method_removed')
    def object_method_undefined_symbol = @symbol_ids.fetch('method_undefined')
    def object_singleton_method_added_symbol = @symbol_ids.fetch('singleton_method_added')
    def object_included_symbol = @symbol_ids.fetch('included')
    def object_prepended_symbol = @symbol_ids.fetch('prepended')
    def object_extended_symbol = @symbol_ids.fetch('extended')
    def object_method_missing_symbol = @symbol_ids.fetch('method_missing')
    def object_const_missing_symbol = @symbol_ids.fetch('const_missing')
    def object_lambda_text_pointer = blob(' (lambda)'.b)
    def object_singleton_text_pointer = blob('#<Class:'.b)
    def object_closing_text_pointer = blob('>'.b)
    def object_constant_missing_pointer = blob('uninitialized constant '.b)
    def object_constant_wrong_pointer = blob('wrong constant name '.b)
    def object_initialize_symbol = @symbol_ids.fetch('initialize')
    def object_respond_missing_symbol = @symbol_ids.fetch('respond_to_missing?')
    def object_copy_initialize_symbol = @symbol_ids.fetch('initialize_copy')
    def object_copy_dup_symbol = @symbol_ids.fetch('initialize_dup')
    def object_copy_clone_symbol = @symbol_ids.fetch('initialize_clone')
    def method_class = cid('Method')
    def unbound_method_class = cid('UnboundMethod')
    def kernel_class = cid('Kernel').nonzero? || object_class
    def object_kernel_raise_symbol = @symbol_ids.fetch('raise')
    def object_kernel_fail_symbol = @symbol_ids.fetch('fail')
    def object_method_parameters
      return '' unless @required_builtins.include?('parameters')
      missing="(if (i32.eq (local.get $id) (i32.const -7)) (then (local.set $pair (call $new_array (i32.const 1))) (i64.store (call $vm_array_data (local.get $pair)) (i64.const #{(@symbol_ids.fetch('rest')<<3)|3})) (drop (call $app_array_push (local.get $result) (local.get $pair))) (return (local.get $result))))"
      if ENV['CHIBURU_REFLECTION_PARAMETER_TABLES']=='1'
        raise Unsupported,'parameter table requires nonnegative IREP ids' if @ireps.any?{|record|record.fetch('id')<0}
        return missing
      end
      missing+@ireps.filter_map do |record|
        enter=record['instructions'].first;next unless enter && enter['op']=='ENTER'
        spec=enter['args'][0];names=record.fetch('local_names',[]);entries=[];slot=0
        ((spec>>18)&31).times{entries << ['req',names[slot]];slot+=1}
        ((spec>>13)&31).times{entries << ['opt',names[slot]];slot+=1}
        if (spec&4096)>0;entries << ['rest',names[slot]];slot+=1;end
        ((spec>>7)&31).times{entries << ['req',names[slot]];slot+=1}
        record['instructions'].select{|i|i['op']=='KARG'}.each{|i|entries << ['keyreq',record['symbols'][i['args'][1]]]}
        entries << ['keyrest',names[slot]] if (spec&2)>0
        entries << ['block',names.last] if (spec&1)>0
        code=entries.map do |kind,name|
          count=name && @symbol_ids[name] ? 2 : 1
          "(local.set $pair (call $new_array (i32.const #{count}))) (i64.store (call $vm_array_data (local.get $pair)) (i64.const #{(@symbol_ids.fetch(kind)<<3)|3})) "+(count==2 ? "(i64.store offset=8 (call $vm_array_data (local.get $pair)) (i64.const #{(@symbol_ids.fetch(name)<<3)|3})) " : '')+"(drop (call $app_array_push (local.get $result) (local.get $pair)))"
        end.join
        "(if (i32.eq (local.get $id) (i32.const #{record['id']})) (then #{code} (return (local.get $result))))"
      end.join
    end
    def object_method_native_arity
      arities={'object_id'=>0,'__id__'=>0,'class'=>0,'+'=>1,'-'=>1,'*'=>1,'/'=>1,'%'=>1,'=='=>1,'<=>'=>1,'size'=>0,'length'=>0,'empty?'=>0,'[]'=>1,'first'=>-1,'last'=>-1}
      arities.filter_map do |name,arity|
        id=@symbol_ids[name]
        next unless id
        encoded=((arity << 3) | 1)
        "(if (i32.eq (local.get $target) (i32.const #{id})) (then (return (i64.const #{encoded}))))"
      end.join
    end
    def object_ivar_indices
      @ivars.each_with_index.map{|name,index|"(if (i32.eq (local.get $name) #{sid(name)} ) (then (return (i32.const #{index}))))"}.join
    end
    def object_ivar_names
      @ivars.each_with_index.map{|name,index|"(if (i32.eq (local.get $slot) (i32.const #{index})) (then (return (i32.const #{@symbol_ids.fetch(name)}))))"}.join
    end
    def constants
      super.gsub('(then (return','(then (global.set $vm_constant_found (i32.const 1)) (return')
    end
    def object_saved_constant_names
      @snapshot['classes'].flat_map do |_,klass|
        klass.fetch('constants',{}).keys.filter_map{|name|next unless @symbol_ids[name];"(if (i32.eq (local.get $owner) (i32.const #{klass['id']})) (then (drop (call $app_array_push (local.get $result) (i64.const #{(@symbol_ids.fetch(name)<<3)|3})))))"}
      end.join
    end
    def object_saved_class_variable_names
      @snapshot['classes'].flat_map do |_,klass|
        klass.fetch('class_variables',{}).keys.filter_map do |name|
          next unless @symbol_ids[name]
          symbol=(@symbol_ids.fetch(name)<<3)|3
          "(if (i32.eq (local.get $candidate) (i32.const #{klass['id']})) (then (drop (call $vm_object_class_variable_local (local.get $candidate) #{sid(name)})) (if (i32.and (global.get $vm_class_variable_found) (i32.eqz (call $vm_object_array_has (local.get $result) (i64.const #{symbol})))) (then (drop (call $app_array_push (local.get $result) (i64.const #{symbol})))))))"
        end
      end.join
    end
    def object_saved_class_variables
      @snapshot['classes'].flat_map do |_,klass|
        klass.fetch('class_variables',{}).filter_map do |name,value|
          next unless @symbol_ids[name]
          begin;bits=@restored.value_number(value);rescue StandardError;next;end
          "(if (i32.and (i32.eq (local.get $owner) (i32.const #{klass['id']})) (i32.eq (local.get $name) #{sid(name)})) (then (if (i32.eqz (global.get $vm_class_variable_shadow)) (then (global.set $vm_class_variable_found (i32.const 1)) (return (i64.const #{bits}))))))"
        end
      end.join
    end
    def object_saved_constants
      # Nested classes are represented by qualified catalog names. Resolve
      # Owner::Child through the same local constant lookup as saved values.
      nested=@snapshot['classes'].filter_map do |name,klass|
        next unless name.include?('::') && !name.start_with?('SingletonClass:')
        owner,_,short=name.rpartition('::');parent=@snapshot['classes'][owner]
        next unless parent && @symbol_ids[short] && !parent.fetch('constants',{}).key?(short)
        "(if (i32.and (i32.eq (local.get $owner) (i32.const #{parent['id']})) (i32.eq (local.get $name) #{sid(short)})) (then (global.set $vm_constant_found (i32.const 1)) (return (call $vm_class_value (i32.const #{klass['id']})))))"
      end.join
      nested+@snapshot['classes'].flat_map do |_,klass|
        klass.fetch('constants',{}).filter_map do |name,value|
          next unless @symbol_ids[name]
          begin;bits=@restored.value_number(value);rescue StandardError;next;end
          "(if (i32.and (i32.eq (local.get $owner) (i32.const #{klass['id']})) (i32.eq (local.get $name) #{sid(name)})) (then (global.set $vm_constant_found (i32.const 1)) (return (i64.const #{bits}))))"
        end
      end.join
    end
    def object_native_method_owner
      %w[object_id __id__ class singleton_class equal? != ! nil? is_a? kind_of? instance_of? respond_to? send __send__ public_send to_s inspect freeze frozen? dup clone instance_variable_get instance_variable_set instance_variable_defined? instance_variables method].filter_map do |name|
        next unless @symbol_ids[name]
        "(if (i32.eq (local.get $name) #{sid(name)}) (then (local.set $owner (i32.const #{kernel_class}))))"
      end.join
    end
    def each_symbol = @symbol_ids.fetch('each')
    def each_pair_symbol = @symbol_ids.fetch('each_pair')
    def default_symbol = @symbol_ids.fetch('default')
    def object_native_respond_to
      common=%w[instance_eval instance_exec tap then yield_self class singleton_class equal? == != ! nil? is_a? kind_of? instance_of? respond_to? send __send__ public_send to_s inspect freeze frozen? object_id __id__ dup clone instance_variable_get instance_variable_set instance_variable_defined? instance_variables]
      method_names=%w[to_proc owner name arity parameters source_location unbind bind bind_call eql? == receiver]
      special=method_names.filter_map{|name|next unless @symbol_ids[name];"(if (i32.eq (local.get $name) #{sid(name)}) (then (return (i32.const 1))))"}.join
      special+=%w[call []].map{|name|"(if (i32.eq (local.get $name) #{sid(name)}) (then (return (i32.eqz (i32.load offset=36 (i32.wrap_i64 (local.get $self)))))))"}.join
      prefix="(if (i32.eq (call $vm_kind (local.get $self)) (i32.const 20)) (then #{special}))"
      names=common.select{|n|@symbol_ids[n]}
      {2=>%w[size length empty? [] []= push << pop shift unshift first last to_a to_ary],3=>%w[size length empty? [] []= keys values to_h to_hash default default_proc],1=>%w[size length bytesize empty? [] to_s to_str],13=>%w[begin end exclude_end?],14=>%w[call [] arity lambda?]}.each do |kind,methods|
        arms=methods.filter_map{|name|next unless @symbol_ids[name];"(if (i32.eq (local.get $name) #{sid(name)}) (then (return (i32.const 1))))"}.join
        prefix+="(if (i32.eq (call $vm_kind (local.get $self)) (i32.const #{kind})) (then #{arms}))"
      end
      prefix+names.map{|name|"(if (i32.eq (local.get $name) #{sid(name)}) (then (return (i32.const 1))))"}.join
    end
    def object_ivar_list
      @ivars.map do |name|
        "(call $vm_object_ivar (local.get $self) #{sid(name)} (i64.const 0) (i32.const 2)) (local.set $t) (local.set $value) (local.set $s) (if (i64.eq (local.get $value) (i64.const 6)) (then (drop (call $app_array_push (local.get $result) (i64.const #{(@symbol_ids.fetch(name)<<3)|3})))))"
      end.join
    end
    def record_bytes_for_instructions(record)
      rows=super
      record['instructions'].each_with_index do |ins,index|
        op=ins['op'];args=ins['args']
        rows[index][2]=args[1] if %w[GETIV SETIV].include?(op)
        rows[index][2]=record['children'].fetch(args[1]) if %w[EXEC METHOD].include?(op)
        rows[index][3]=record['children'].fetch(args[2]) if %w[TDEF SDEF].include?(op)
      end
      rows
    end
    def object_symbol(index)
      "(i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul #{index} (i32.const 4))))"
    end
    def object_result
      '(local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) '+put(a,'(local.get $value)')
    end
    def handler(op)
      case op
      when 'GETIV','SETIV'
        value=op=='SETIV' ? reg(a) : '(i64.const 0)'
        "(call $vm_object_ivar (local.get $self) #{object_symbol(b)} #{value} (i32.const #{op=='SETIV' ? 1 : 0})) "+object_result
      when 'OCLASS' then put(a,"(call $vm_class_value (i32.const #{object_class}))")
      when 'TCLASS' then put(a,'(call $vm_class_value (global.get $vm_target_class))')
      when 'CLASS','MODULE'
        "(call $vm_object_define_class_checked #{reg(a)} #{object_symbol(b)} #{op=='MODULE' ? '(i64.const 0)' : reg('(i32.add (local.get $a) (i32.const 1))')} (i32.const #{op=='MODULE' ? 1 : 0})) "+object_result
      when 'METHOD' then put(a,'(call $vm_closure (local.get $b) (local.get $self) (local.get $frame))')
      when 'EXEC' then "(call $vm_object_exec_body #{reg(a)} (local.get $b)) "+object_result
      when 'DEF'
        "(call $vm_object_define_method (i32.load offset=32 (i32.wrap_i64 #{reg(a)})) #{object_symbol(b)} (i32.load offset=32 (i32.wrap_i64 #{reg('(i32.add (local.get $a) (i32.const 1))')})) #{reg('(i32.add (local.get $a) (i32.const 1))')}) "+put(a,"(i64.or (i64.shl (i64.extend_i32_u #{object_symbol(b)}) (i64.const 3)) (i64.const 3))")
      when 'TDEF','SDEF'
        owner=op=='TDEF' ? '(global.get $vm_target_class)' : "(call $vm_object_singleton #{reg(a)} (i32.const 1))"
        "(call $vm_object_define_method #{owner} #{object_symbol(b)} (local.get $c) (i64.const 0)) "+put(a,"(i64.or (i64.shl (i64.extend_i32_u #{object_symbol(b)}) (i64.const 3)) (i64.const 3))")
      when 'SCLASS' then "(if (i32.or (i32.eq (call $vm_kind #{reg(a)}) (i32.const 12)) (i32.or (i64.eq (i64.and #{reg(a)} (i64.const 7)) (i64.const 1)) (i64.eq (i64.and #{reg(a)} (i64.const 7)) (i64.const 3)))) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{type_error_class}))) (br $event))) "+put(a,"(call $vm_class_value (call $vm_object_singleton #{reg(a)} (i32.const 1)))")
      when 'ALIAS'
        missing="(call $vm_name_error #{object_symbol(b)})"
        "(call $vm_object_alias (global.get $vm_target_class) #{object_symbol(a)} #{object_symbol(b)}) (local.set $status) (if (local.get $status) (then (local.set $value #{missing}) (br $event)))"
      when 'UNDEF' then "(if (call $vm_object_undef_method (global.get $vm_target_class) #{object_symbol(a)}) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{name_error_class}))) (br $event)))"
      when 'GETCONST' then "(call $vm_object_lexical_constant_checked (global.get $vm_lexical_class) #{object_symbol(b)}) "+object_result
      when 'GETMCNST' then "(call $vm_object_constant_checked (i32.load offset=32 (i32.wrap_i64 #{reg(a)})) #{object_symbol(b)} (i32.const 1)) "+object_result
      when 'SETCONST' then "(call $vm_object_set_constant (call $vm_object_variable_owner (global.get $vm_target_class)) #{object_symbol(b)} #{reg(a)})"
      when 'SETMCNST' then "(call $vm_object_set_constant (i32.load offset=32 (i32.wrap_i64 #{reg('(i32.add (local.get $a) (i32.const 1))')})) #{object_symbol(b)} #{reg(a)})"
      when 'LAMBDA' then '(call $vm_object_record_nesting (local.get $b) (global.get $vm_object_nesting)) '+super
      when 'GETGV' then '(i32.store8 (i32.add (i32.const '+object_global_presence.to_s+') '+object_symbol(b)+') (i32.const 1)) '+super
      when 'SETGV' then '(i32.store8 (i32.add (i32.const '+object_global_presence.to_s+') '+object_symbol(b)+') (i32.const 1)) '+super
      when 'GETCV' then "(call $vm_object_class_variable_checked (call $vm_object_variable_owner (global.get $vm_target_class)) #{object_symbol(b)} (i32.const 1)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) "+put(a,'(local.get $value)')
      when 'SETCV' then "(local.set $status (call $vm_object_set_class_variable (global.get $vm_target_class) #{object_symbol(b)} #{reg(a)})) (if (i32.eq (local.get $status) (i32.const 2)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{runtime_error_class}))) (br $event))) (if (local.get $status) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{frozen_error_class}))) (br $event)))"
      when 'ARGARY' then "(if (i32.and (local.get $b) (i32.const 1073741824)) (then (call $vm_object_argary (local.get $regs) (local.get $a) (local.get $b) (local.get $desc) (local.get $block) (local.get $argv) (local.get $argc))) (else #{put(a,'(i64.const 18)')}))"
      when 'SUPER'
        args='(i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 1)) (i32.const 8)))'
        "(call $vm_object_super (local.get $self) #{args} (local.get $b) (local.get $argv) (local.get $argc) (local.get $block)) "+object_result
      else
        code=super
        op.start_with?('SSEND') ? '(global.set $vm_object_allow_private (i32.const 1)) '+code : code
      end
    end
    def runtime_template
      template=super



# object vm_send behavior is applied structurally by ObjectVmSendIR.

























      # vm_exec_object_body is emitted with its final ID by the typed writer.
      object_runtime='{{native_object_runtime_fields}}'
      @vcall_wrapper_ir ||= ObjectNativeIR::IR::Template.load(File.join(__dir__,'vcall_wrapper.folded-ir.json'))
      vcall_wrapper=ModuleIR::AssemblyCatalog.capture_section { @vcall_wrapper_ir.bind.write_fields }
      message=ModuleIR::AssemblyCatalog.capture_section { object_message_runtime }
      inspect=ModuleIR::AssemblyCatalog.capture_section { object_inspect_runtime }
      @runtime_main_plan.append_section(message).append_section(inspect).slot(:native_object_runtime_fields).append_section(vcall_wrapper)
      return '' if @runtime_plan_only
      template+message+inspect+object_runtime+vcall_wrapper
    end
    def builtins
      previous=super
      previous=previous.gsub('(call $vm_exec (i32.load offset=32 (local.get $p)) (i64.load offset=40 (local.get $p)) (local.get $argv) (local.get $argc) (i64.const 0) (i32.wrap_i64 (i64.load offset=48 (local.get $p))) (i32.and (i32.load offset=36 (local.get $p)) (i32.const 1)))','(call $vm_object_call_closure (local.get $p) (local.get $argv) (local.get $argc) (local.get $block))')
      previous=previous.sub('(call $vm_exec (local.get $id) (local.get $v) (local.get $argv) (local.get $argc) (local.get $block) (i32.const 0) (i32.const 1))','(call $vm_object_exec_method (local.get $id) (local.get $v) (local.get $argv) (local.get $argc) (local.get $block) (global.get $vm_found_owner) (global.get $vm_found_name) (global.get $vm_found_body))')
      args='(local.get $argv)';first='(i64.load (local.get $argv))';klass='(i32.load offset=32 (local.get $p))'
      value=->(x){"(return (i32.const 0) #{x} (i64.const 0))"}
      bool=->(x){"(select (i64.const 6) (i64.const 2) #{x})"}
      klass_only=->(x){"(if (i32.eq (local.get $kind) (i32.const 11)) (then #{x}))"}
      bodies={
        'singleton_class'=>value.call('(call $vm_class_value (call $vm_object_singleton (local.get $self) (i32.const 1)))'),
        'kind_of?'=>value.call(bool.call("(call $vm_is_a (local.get $self) #{first})")),
        'instance_of?'=>value.call(bool.call("(i32.eq (call $vm_class (local.get $self)) (i32.load offset=32 (i32.wrap_i64 #{first})))")),
        'object_id'=>value.call('(i64.or (i64.shl (if (result i64) (local.get $p) (then (i64.load offset=16 (local.get $p))) (else (local.get $self))) (i64.const 3)) (i64.const 1))'),
        '__id__'=>value.call('(i64.or (i64.shl (if (result i64) (local.get $p) (then (i64.load offset=16 (local.get $p))) (else (local.get $self))) (i64.const 3)) (i64.const 1))'),
        'superclass'=>klass_only.call(value.call("(if (result i64) (call $vm_parent #{klass}) (then (call $vm_class_value (call $vm_parent #{klass}))) (else (i64.const 0)))")),
        'name'=>klass_only.call(value.call("(call $vm_object_class_name #{klass})")),
        'ancestors'=>klass_only.call(value.call("(call $vm_object_ancestors #{klass})")),
        'allocate'=>klass_only.call(value.call("(call $vm_instance #{klass})")),
        'respond_to?'=>"(if (i32.or (i32.lt_u (local.get $argc) (i32.const 1)) (i32.gt_u (local.get $argc) (i32.const 2))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_object_respond_dispatch (local.get $self) (call $vm_name #{first}) (if (result i32) (i32.eq (local.get $argc) (i32.const 2)) (then (i32.eqz (call $false_value (i64.load offset=8 (local.get $argv))))) (else (i32.const 0)))))",
        'method_defined?'=>klass_only.call(value.call(bool.call("(i32.and (call $vm_object_method_present #{klass} (call $vm_name #{first})) (i32.ne (global.get $vm_found_visibility) (i32.const 1)))"))),
        'instance_variable_get'=>"(return (call $vm_object_ivar (local.get $self) (call $vm_name #{first}) (i64.const 0) (i32.const 0)))",
        'instance_variable_set'=>"(return (call $vm_object_ivar (local.get $self) (call $vm_name #{first}) (i64.load offset=8 (local.get $argv)) (i32.const 1)))",
        'instance_variable_defined?'=>"(return (call $vm_object_ivar (local.get $self) (call $vm_name #{first}) (i64.const 0) (i32.const 2)))",
        'remove_instance_variable'=>"(return (call $vm_object_ivar (local.get $self) (call $vm_name #{first}) (i64.const 0) (i32.const 3)))",
        'instance_variables'=>value.call('(call $vm_object_ivars (local.get $self))'),
        'const_get'=>klass_only.call("(if (i32.or (i32.eqz (call $vm_positional_count (local.get $argc))) (i32.gt_u (call $vm_positional_count (local.get $argc)) (i32.const 2))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (call $vm_name #{first})) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (call $vm_object_constant_path (local.get $self) #{klass} (call $vm_name #{first}) (if (result i32) (i32.eq (call $vm_positional_count (local.get $argc)) (i32.const 2)) (then (i32.eqz (call $false_value (i64.load offset=8 (local.get $argv))))) (else (i32.const 1)))))"),
        'const_set'=>klass_only.call(object_native_arity(2,2)+"(if (i32.eqz (call $vm_name #{first})) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (call $vm_object_set_constant_checked #{klass} (call $vm_name #{first}) (i64.load offset=8 (local.get $argv))))"),
        'const_defined?'=>klass_only.call(object_native_arity(1,2)+"(if (i32.eqz (call $vm_object_valid_constant_name (call $vm_name #{first}))) (then (return (i32.const 1) (call $vm_object_constant_error (call $vm_name #{first}) (i32.const 1)) (i64.const 0)))) (drop (call $vm_object_constant #{klass} (call $vm_name #{first}) (if (result i32) (i32.gt_u (local.get $argc) (i32.const 1)) (then (i64.ne (i64.load offset=8 (local.get $argv)) (i64.const 2))) (else (i32.const 1))))) "+value.call(bool.call('(global.get $vm_constant_found)'))),
        '__method__'=>value.call('(if (result i64) (global.get $vm_method_name) (then (i64.or (i64.shl (i64.extend_i32_u (global.get $vm_method_name)) (i64.const 3)) (i64.const 3))) (else (i64.const 0)))'),
        'iterator?'=>value.call(bool.call('(i64.ne (i64.load offset=24 (local.get $parent)) (i64.const 0))')),
        '__callee__'=>value.call('(i64.or (i64.shl (i64.extend_i32_u (global.get $vm_method_name)) (i64.const 3)) (i64.const 3))'),
        'initialize'=>"(if (i32.eq (local.get $kind) (i32.const 4)) (then #{value.call('(local.get $self)')}))",
        'initialize_copy'=>"(if (i32.eq (local.get $kind) (i32.const 13)) (then (if (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $self))) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0)))) (if (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.ne (call $vm_kind #{first}) (i32.const 13)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (memory.copy (i32.add (i32.wrap_i64 (local.get $self)) (i32.const 32)) (i32.add (i32.wrap_i64 #{first}) (i32.const 32)) (i32.const 24)) #{value.call('(local.get $self)')}))",
        'inherited'=>"(if (i32.eq (local.get $kind) (i32.const 11)) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{value.call('(i64.const 0)')}))"
      }
      %w[is_a? kind_of? instance_of?].each do |name|
        body=bodies[name] || value.call(bool.call("(call $vm_is_a (local.get $self) #{first})"))
        bodies[name]="(if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.ne (call $vm_kind #{first}) (i32.const 11)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) "+body
      end
      bodies['respond_to?']=bodies['respond_to?'].sub('(return (call $vm_object_respond_dispatch',"(if (i32.eqz (call $vm_name #{first})) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (call $vm_object_respond_dispatch")
      bodies['freeze']="(local.set $id (call $vm_object_singleton (local.get $self) (i32.const 0))) (if (local.get $id) (then (i32.store offset=4 (i32.wrap_i64 (call $vm_class_value (local.get $id))) (i32.const 1))))"
      {'public_method_defined?'=>0,'protected_method_defined?'=>2,'private_method_defined?'=>1}.each do |name,visibility|
        bodies[name]=klass_only.call(value.call(bool.call("(i32.and (call $vm_object_method_present #{klass} (call $vm_name #{first})) (i32.eq (global.get $vm_found_visibility) (i32.const #{visibility})))")))
      end
      %w[include prepend extend].each do |name|
        owner=name=='extend' ? '(call $vm_object_singleton (local.get $self) (i32.const 1))' : klass
        immediate_guard=name=='extend' ? "(if (i32.eq (call $vm_kind (local.get $self)) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) " : ''
        bodies[name]=immediate_guard+"(return (call $vm_object_include (local.get $self) #{owner} #{args} (local.get $argc) (i32.const #{name=='prepend' ? 1 : name=='extend' ? 2 : 0})))"
      end
      %w[class_eval module_eval class_exec module_exec instance_eval instance_exec].each do |name|
        owner=name.start_with?('instance_') ? '(call $vm_object_singleton (local.get $self) (i32.const 1))' : klass
        # instance_exec changes self and method-definition scope, while constant
        # definitions keep the caller's lexical CLASS/MODULE context.
        target=name=='instance_exec' ? '(global.get $vm_target_class)' : owner
        bodies[name]="(return (call $vm_object_eval (local.get $self) #{owner} #{target} #{args} (local.get $argc) (local.get $block)))"
      end
      %w[define_method define_singleton_method].each do |name|
        owner=name=='define_singleton_method' ? '(call $vm_object_singleton (local.get $self) (i32.const 1))' : klass
        immediate_singleton_error="(if (i32.or (i32.or (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1)) (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 3))) (i32.eq (call $vm_kind (local.get $self)) (i32.const 12))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) "
        frozen_singleton_error=<<~WAT
          (if (i32.ne (call $vm_kind (local.get $self)) (i32.const 0))
            (then
              (if (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $self))) (i32.const 1))
                (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0))))))
        WAT
        receiver_guard=name=='define_singleton_method' ? immediate_singleton_error+frozen_singleton_error : '' 
        bodies[name]=receiver_guard+"(local.set $v (if (result i64) (i32.gt_u (local.get $argc) (i32.const 1)) (then (i64.load offset=8 (local.get $argv))) (else (local.get $block)))) (if (i32.ne (call $vm_kind (local.get $v)) (i32.const 10)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (call $vm_object_define_method #{owner} (call $vm_name #{first}) (i32.load offset=32 (i32.wrap_i64 (local.get $v))) (local.get $v)) "+value.call(first)
      end
      %w[attr_reader attr_writer attr_accessor].each do |name|
        bodies[name]=klass_only.call("(return (call $vm_object_attributes #{klass} (local.get $argv) (local.get $argc) (i32.const #{name=='attr_reader' ? 1 : name=='attr_writer' ? 2 : 3})))")
      end
      bodies['attr']=klass_only.call("(local.set $id (call $vm_positional_count (local.get $argc))) (if (i32.or (i32.eqz (local.get $id)) (i32.gt_u (local.get $id) (i32.const 2))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.ne (local.get $id) (local.get $argc)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (call $vm_object_attributes #{klass} (local.get $argv) (i32.const 1) (if (result i32) (i32.eq (local.get $id) (i32.const 2)) (then (if (result i32) (call $false_value (i64.load offset=8 (local.get $argv))) (then (i32.const 1)) (else (i32.const 3)))) (else (i32.const 1)))) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) #{value.call('(i64.const 6)')}")
      %w[method public_method singleton_method instance_method].each do |name|
        bodies[name]="(if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.and (i64.ne (i64.and #{first} (i64.const 7)) (i64.const 3)) (i32.ne (call $vm_kind #{first}) (i32.const 1))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) "+(name=='singleton_method' ? "(local.set $id (call $vm_object_dispatch_class (local.get $self))) (if (i32.or (i32.eqz (i32.and (call $vm_object_class_flags (local.get $id)) (i32.const 2))) (i32.eq (call $vm_object_lookup_own (local.get $id) (call $vm_name #{first})) (i32.const -1))) (then (return (i32.const 1) (call $vm_name_error (call $vm_name #{first})) (i64.const 0)))) " : '')+"(return (call $vm_object_method (local.get $self) (call $vm_name #{first}) (i32.const #{name=='instance_method' ? 1 : 0})))"
      end
      method_bodies={
        'inspect'=>value.call('(call $vm_object_method_inspect (local.get $self))'),
        'to_s'=>value.call('(call $vm_object_method_inspect (local.get $self))'),
        'dup'=>value.call('(call $vm_object_method_copy (local.get $self) (i64.load offset=40 (local.get $p)) (i32.load offset=36 (local.get $p)))'),
        'clone'=>value.call('(call $vm_object_method_copy (local.get $self) (i64.load offset=40 (local.get $p)) (i32.load offset=36 (local.get $p)))'),
        'to_proc'=>"(if (i32.load offset=36 (local.get $p)) (then (return (i32.const 1) (call $vm_error (i32.const #{method_error_class})) (i64.const 0)))) (local.set $v (call $vm_native_proc (local.get $self))) (i32.store offset=40 (i32.wrap_i64 (local.get $v)) (i32.const 3)) #{value.call('(local.get $v)')}",
        'call'=>"(return (call $vm_object_method_call (local.get $self) (i64.load offset=40 (local.get $p)) (local.get $argv) (local.get $argc) (local.get $block) (local.get $parent)))",
        '[]'=>"(return (call $vm_object_method_call (local.get $self) (i64.load offset=40 (local.get $p)) (local.get $argv) (local.get $argc) (local.get $block) (local.get $parent)))",
        'owner'=>value.call('(call $vm_class_value (i32.load offset=48 (local.get $p)))'),
        'receiver'=>value.call('(i64.load offset=40 (local.get $p))'),
        'name'=>value.call('(i64.or (i64.shl (i64.extend_i32_u (i32.load offset=52 (local.get $p))) (i64.const 3)) (i64.const 3))'),
        'original_name'=>value.call('(i64.load offset=64 (local.get $p))'),
        'arity'=>value.call('(call $vm_object_method_arity (local.get $p))'),
        'parameters'=>value.call('(call $vm_object_parameters (i32.load offset=32 (local.get $p)))'),
        'source_location'=>value.call('(i64.const 0)'),
        'unbind'=>value.call('(call $vm_object_method_copy (local.get $self) (i64.const 0) (i32.const 1))'),
        'bind'=>"(if (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (i32.load offset=36 (local.get $p))) (then (return (i32.const 1) (call $vm_error (i32.const #{method_error_class})) (i64.const 0)))) (if (i32.and (i32.eqz (i32.and (call $vm_object_class_flags (i32.load offset=48 (local.get $p))) (i32.const 1))) (i32.eqz (call $vm_object_class_below (call $vm_object_dispatch_class #{first}) (i32.load offset=48 (local.get $p))))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) #{value.call("(call $vm_object_method_copy (local.get $self) #{first} (i32.const 0))")}",
        'bind_call'=>"(if (i32.eqz (i32.load offset=36 (local.get $p))) (then (return (i32.const 1) (call $vm_error (i32.const #{method_error_class})) (i64.const 0)))) (if (i32.and (i32.eqz (i32.and (call $vm_object_class_flags (i32.load offset=48 (local.get $p))) (i32.const 1))) (i32.eqz (call $vm_object_class_below (call $vm_object_dispatch_class #{first}) (i32.load offset=48 (local.get $p))))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i32.eqz (call $vm_positional_count (local.get $argc))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_object_method_call (local.get $self) #{first} (i32.add (local.get $argv) (i32.const 8)) (i32.sub (local.get $argc) (i32.const 1)) (local.get $block) (local.get $parent)))",
        'super_method'=>value.call('(call $vm_object_method_super (local.get $self))'),
        'eql?'=>value.call("(call $vm_object_method_equal (local.get $self) #{first})"),
        '=='=>value.call("(call $vm_object_method_equal (local.get $self) #{first})")
      }
      %w[<< >>].each do |name|
        method_bodies[name]="(if (i32.or (i32.load offset=36 (local.get $p)) (i32.ne (local.get $argc) (i32.const 1))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.and (i32.ne (call $vm_kind #{first}) (i32.const 10)) (i32.eqz (call $vm_object_respond_to #{first} #{sid('call')}))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) #{value.call("(call $vm_proc_compose (local.get $self) #{first} (i32.const #{name=='<<' ? 1 : 0}))")}" 
      end
      method_code=method_bodies.filter_map{|name,body|next unless @symbol_ids[name];"(if (i32.eq (local.get $name) #{sid(name)}) (then #{body}))"}.join
      previous="(if (i32.eq (local.get $kind) (i32.const 20)) (then #{method_code}))"+previous
      %w[dup clone].each do |name|
        bodies[name]="(if (i32.or (i32.eq (local.get $kind) (i32.const 0)) (i32.eq (local.get $kind) (i32.const 12))) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (i32.const 0) (local.get $self) (i64.const 0)))) (if (i32.eq (local.get $kind) (i32.const 11)) (then (return (i32.const 0) (call $vm_object_copy_class (local.get $self) (i32.const #{name=='clone' ? 1 : 0})) (i64.const 0)))) (if (i32.or (i32.eq (local.get $kind) (i32.const 3)) (i32.or (i32.eq (local.get $kind) (i32.const 4)) (i32.or (i32.eq (local.get $kind) (i32.const 2)) (i32.eq (local.get $kind) (i32.const 13))))) (then (return (call $vm_object_copy (local.get $self) (i32.const #{name=='clone' ? 1 : 0}) (local.get $parent)))))"
      end
      bodies['ancestors']=klass_only.call(value.call("(call $vm_object_full_ancestors #{klass})"))
      bodies['included_modules']=klass_only.call(value.call("(call $vm_object_included_modules #{klass})"))
      bodies['include?']=klass_only.call("(if (i32.or (i32.ne (call $vm_kind #{first}) (i32.const 11)) (i32.eqz (i32.and (call $vm_object_class_flags (i32.load offset=32 (i32.wrap_i64 #{first}))) (i32.const 1)))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) #{value.call(bool.call("(i32.and (i32.ne #{klass} (i32.load offset=32 (i32.wrap_i64 #{first}))) (call $vm_object_class_below #{klass} (i32.load offset=32 (i32.wrap_i64 #{first}))))"))}")
      bodies['subclasses']=klass_only.call(value.call("(call $vm_object_subclasses #{klass})"))
      bodies['singleton_class?']=klass_only.call(value.call(bool.call("(i32.and (call $vm_object_class_flags #{klass}) (i32.const 2))")))
      bodies['attached_object']=klass_only.call("(if (i32.eqz (i32.and (call $vm_object_class_flags #{klass}) (i32.const 2))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) "+value.call("(call $vm_object_attachment #{klass})"))
      %w[< <= > >= <=>].each_with_index do |name,index|
        bodies[name]=klass_only.call("(return (call $vm_object_class_compare #{klass} #{first} (i32.const #{index})))")
      end
      bodies['nesting']=klass_only.call("(if (i32.eq #{klass} (i32.const #{module_class})) (then #{value.call('(call $vm_object_nesting_copy (global.get $vm_object_nesting))')}))")
      bodies['global_variables']=value.call('(call $vm_object_global_variables)')
      bodies['local_variables']=value.call('(call $vm_object_local_variables)')
      bodies['constants']=klass_only.call(value.call("(call $vm_object_all_constant_names #{klass} (if (result i32) (local.get $argc) (then (i32.eqz (call $false_value #{first}))) (else (i32.const 1))))"))
      bodies['remove_const']=klass_only.call("(return (call $vm_object_remove_constant #{klass} (call $vm_name #{first})))")
      # Class variables have their own storage path, separate from constants.
      bodies['class_variable_defined?']=klass_only.call("(if (i32.or (i32.lt_u (call $vm_positional_count (local.get $argc)) (i32.const 1)) (i32.gt_u (call $vm_positional_count (local.get $argc)) (i32.const 2))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (call $vm_object_valid_class_variable_name (call $vm_name #{first}))) (then (return (i32.const 1) (call $vm_name_error (call $vm_name #{first})) (i64.const 0)))) (drop (call $vm_object_class_variable #{klass} (call $vm_name #{first}) (if (result i32) (i32.gt_u (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (i32.eqz (call $false_value (i64.load offset=8 (local.get $argv))))) (else (i32.const 1))))) "+value.call(bool.call("(i32.or (global.get $vm_class_variable_found) (global.get $vm_class_variable_conflict))")))
      bodies['class_variable_get']=klass_only.call("(if (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (call $vm_object_valid_class_variable_name (call $vm_name #{first}))) (then (return (i32.const 1) (call $vm_name_error (call $vm_name #{first})) (i64.const 0)))) (return (call $vm_object_class_variable_checked #{klass} (call $vm_name #{first}) (i32.const 1)))")
      bodies['class_variable_set']=klass_only.call("(if (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 2)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (call $vm_object_valid_class_variable_name (call $vm_name #{first}))) (then (return (i32.const 1) (call $vm_name_error (call $vm_name #{first})) (i64.const 0)))) (local.set $s (call $vm_object_set_class_variable #{klass} (call $vm_name #{first}) (i64.load offset=8 (local.get $argv)))) (if (i32.eq (local.get $s) (i32.const 2)) (then (return (i32.const 1) (call $vm_error (i32.const #{runtime_error_class})) (i64.const 0)))) (if (local.get $s) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0)))) "+value.call('(i64.load offset=8 (local.get $argv))'))
      class_variable_inherit='(if (result i32) (i32.eqz (call $vm_positional_count (local.get $argc))) (then (i32.const 1)) (else (i64.ne (i64.load (local.get $argv)) (i64.const 2))))'
      class_variable_names=value.call("(call $vm_object_class_variable_names #{klass} #{class_variable_inherit})")
      bodies['class_variables']=klass_only.call("(if (i32.gt_u (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) "+class_variable_names)
      bodies['remove_class_variable']=klass_only.call("(if (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_object_remove_class_variable #{klass} (call $vm_name #{first})))")
      %w[methods public_methods private_methods protected_methods singleton_methods instance_methods public_instance_methods private_instance_methods protected_instance_methods].each do |name|
        owner=name.include?('instance_') ? klass : name=='singleton_methods' ? '(call $vm_object_singleton (local.get $self) (i32.const 1))' : '(call $vm_object_dispatch_class (local.get $self))'
        visibility=name.start_with?('private_') ? 1 : name.start_with?('protected_') ? 2 : name=='instance_methods' ? 3 : 0
        inherit=name=='singleton_methods' ? '(i32.const 0)' : '(if (result i32) (local.get $argc) (then (i64.ne (i64.load (local.get $argv)) (i64.const 2))) (else (i32.const 1)))'
        bodies[name]=value.call("(call $vm_object_method_names #{owner} #{inherit} (i32.const #{visibility}))")
      end
      alias_missing_name='(call $vm_name (i64.load offset=8 (local.get $argv)))'
      alias_missing="(call $vm_name_error #{alias_missing_name})"
      bodies['alias_method']=klass_only.call("(local.set $s (call $vm_object_alias #{klass} (call $vm_name #{first}) #{alias_missing_name})) (if (local.get $s) (then (return (i32.const 1) #{alias_missing} (i64.const 0)))) "+value.call(first))
      %w[public private protected module_function].each_with_index do |name,index|
        bodies[name]=klass_only.call("(return (call $vm_object_set_visibility (local.get $self) #{klass} (local.get $argv) (local.get $argc) (i32.const #{index})))")
      end
      %w[remove_method undef_method].each do |name|
        bodies[name]=klass_only.call("(return (call $vm_object_remove_methods (local.get $self) #{klass} (local.get $argv) (local.get $argc) (i32.const #{name=='remove_method' ? -6 : -2})))")
      end
      send_literals = {}
      ObjectBuiltinNativeIR::REFLECTIVE_SEND.each do |name|
        body = ObjectBuiltinNativeIR.reflective_send_body(self, name, send_literals)
        bodies[name] = ModuleIR::NativeFoldedRecipeIR::Writer.sequence(body)
      end
      if (main_id=@snapshot['main_object_id'])
        main_at=@restored.offsets.fetch(main_id)
        main_text=blob('main'.b)
        encoding_text=blob('UTF-8'.b)
        bodies['__ENCODING__']="(if (i64.eq (local.get $self) (i64.const #{main_at})) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{value.call("(call $string_copy (i32.const #{encoding_text}) (i32.const 5))")}))"
        %w[to_s inspect].each do |name|
          bodies[name]="(if (i64.eq (local.get $self) (i64.const #{main_at})) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{value.call("(call $string_copy (i32.const #{main_text}) (i32.const 4))")}))" + "(if (i32.or (i32.eq (call $vm_kind (local.get $self)) (i32.const 4)) (i32.eq (call $vm_kind (local.get $self)) (i32.const 11))) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{value.call("(call $vm_object_default_text (local.get $self))")}))"
        end
        # Toplevel#include affects the main object's class (Object), so the
        # included methods and constants participate in normal lookup.
        bodies['include']="(if (i64.eq (local.get $self) (i64.const #{main_at})) (then (return (call $vm_object_include (call $vm_class_value (i32.const #{object_class})) (i32.const #{object_class}) (local.get $argv) (local.get $argc) (i32.const 0)))))"+bodies.fetch('include')
      end
      bodies['new']=klass_only.call("(if (i32.or (i32.eq #{klass} (i32.const #{class_class})) (i32.eq #{klass} (i32.const #{module_class}))) (then (return (call $vm_object_class_new (local.get $argv) (local.get $argc) (local.get $block) (i32.eq #{klass} (i32.const #{module_class}))))))")
      bodies['new']="(if (i32.and (i32.eq (call $vm_kind (local.get $self)) (i32.const 11)) (i32.ne (i32.and (call $vm_object_class_flags (i32.load offset=32 (local.get $p))) (i32.const 2)) (i32.const 0))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) "+bodies.fetch('new')
      %w[object_id __id__].each do |selector|
        bodies[selector]="(if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) "+bodies.fetch(selector)
      end
      %w[new allocate].each do |name|
        bodies[name]="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.or (i32.eq #{klass} (i32.const #{method_class})) (i32.eq #{klass} (i32.const #{unbound_method_class})))) (then (return (i32.const 1) (call $vm_error (i32.const #{method_error_class})) (i64.const 0)))) "+bodies.fetch(name)
      end
      own=bodies.filter_map do |name,body|
        next unless @symbol_ids[name]
        next if @trim && !@dynamic_names && !@required_builtins.include?(name)
        @emitted_builtins << name
        "(if (i32.eq (local.get $name) #{sid(name)}) (then #{body}))"
      end.join("\n")
      own+previous
    end
    # Evaluated by GenericGenerator's ordered placeholder pass, after all
    # downstream runtime-template rewrites have finished.
    def native_object_runtime_fields
      ObjectNativeIR.runtime_fields(self)
    end
  end
  VmObjectParity.prepend(VmObjectParityNativeBuiltins)
  GenericGenerator.prepend(VmObjectParity)
end
