# frozen_string_literal: true
module ChiburuPrototype
  # Definition-time Ruby state is retained explicitly for the request VM.
  # Generated accessors use ordinary RITE instructions and the existing ivar ABI.
  module GuestCoreDefinitions
    def initialize(bytes)
      super
      @guest_environment_values = {}
      @definition_frames=[]; @record_owners={}; @global_variables={}; @method_native_aliases={}; @method_closures={}; @method_definition_names={}; @method_definition_tokens={}; @method_ruby2_keywords={}; @irep_ruby2_keywords={}; @next_method_definition_token=0; @class_values={}; @record_nesting={}; @execution_ids=[]; @execution_receivers=[]; @execution_method_entries=[]; @execution_method_names=[]; @execution_closures=[]
      names=@rite.records.flat_map{|r|r[:symbols]}
      if names.include?('BasicObject')
        @classes['BasicObject']={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>nil,'builtin'=>true}
        @classes['Object']['super']=@classes['BasicObject']['id']
      end
      %w[Module Comparable].each do |name|
        next unless names.include?(name) || (name=='Module' && @rite.records.any?{|r|r[:instructions].any?{|i|i[:op]=='MODULE'}})
        @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>1,'builtin'=>true}
        @classes[name]['module']=true if name=='Comparable'
      end
      %w[Enumerable Comparable Kernel].each{|name|if @classes[name];@classes[name]['module']=true;@classes[name]['super']=nil;end}
      @classes['Kernel'] ||= {'id'=>ClosureValues::CLASS_IDS.fetch('Kernel'),'super'=>nil,'builtin'=>true,'module'=>true}
      (@classes['Object']['includes'] ||= []).unshift('Kernel') unless @classes['Object'].fetch('includes', []).include?('Kernel')
      # Rack and other portable Ruby libraries inspect these path constants
      # before performing any filesystem operation. Keep the class hierarchy
      # truthful while exposing only the path-separator contract below.
      next_id=(@classes.values.map{|entry|entry['id']}.compact+ClosureValues::CLASS_IDS.values).max+1
      @classes['IO'] ||= {'id'=>next_id,'super'=>@classes.fetch('Object')['id'],'builtin'=>true,'file_constants_core'=>'path-separators-v1'}
      next_id=(@classes.values.map{|entry|entry['id']}.compact+ClosureValues::CLASS_IDS.values).max+1
      @classes['File'] ||= {'id'=>next_id,'super'=>@classes.fetch('IO')['id'],'builtin'=>true,'file_constants_core'=>'path-separators-v1'}
      if names.include?('Random')
        next_id=(@classes.values.map{|entry|entry['id']}.compact+ClosureValues::CLASS_IDS.values).max+1
        @classes['Random'] ||= {'id'=>next_id,'super'=>@classes.fetch('Object')['id'],'builtin'=>true,
          'random_core'=>'capture-urandom-v1','native_methods'=>['urandom']}
      end
    end

    def install_core(bytes)
      closure_class_contract!
      {'Float'=>'Numeric','Range'=>'Object','Symbol'=>'Object','Enumerable'=>'Object','Comparable'=>'Object','Module'=>'Object','Enumerator'=>'Object','NilClass'=>'Object','TrueClass'=>'Object','FalseClass'=>'Object'}.each do |name,parent|
        @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
      end
      %w[Enumerable Comparable Kernel].each{|name|@classes[name]['module']=true;@classes[name]['super']=nil}
      @classes['Class']['super']=@classes['Module']['id']
      {'TypeError'=>'StandardError','RangeError'=>'StandardError','ZeroDivisionError'=>'StandardError','IndexError'=>'StandardError','NameError'=>'StandardError','NoMethodError'=>'NameError','RegexpError'=>'StandardError','ScriptError'=>'Exception','SyntaxError'=>'ScriptError','LoadError'=>'ScriptError','NotImplementedError'=>'ScriptError'}.each do |name,parent|
        @classes[name] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
      end
      @classes['ThreadError'] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch('StandardError')['id'],'builtin'=>true}
      @classes['EncodingError'] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch('StandardError')['id'],'builtin'=>true}
      %w[UndefinedConversionError InvalidByteSequenceError].each do |suffix|
        full='Encoding::'+suffix
        @classes[full] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes['EncodingError']['id'],'builtin'=>true}
      end
      (@classes['Object']['includes'] ||= []).unshift('Kernel') unless @classes['Object'].fetch('includes', []).include?('Kernel')
      @method_visibility['Range#initialize_copy']='private'
      @method_visibility['Module#ruby2_keywords']='private'
      @method_visibility['Kernel#eval']='private'
      @method_visibility['Kernel#caller_locations']='private'
      @method_visibility['Kernel#caller']='private'
      @method_visibility['Kernel#raise']='private'
      @method_visibility['Kernel#fail']='private'
      core=RiteLite.new(bytes)
      offset=@rite.records.length
      imported=Marshal.load(Marshal.dump(core.records))
      imported.each{|r|r[:id]+=offset;r[:children].map!{|id|id+offset};CoreOperations.annotate!(r)}
      @rite.records.first[:children] << offset
      @rite.records.concat(imported)
      @initializer_capture_slots=nil
      (@installed_core_roots ||= []) << offset
      # The core RITE executes before application initialization and may
      # reference built-in constants such as Object and String. Publish the
      # canonical ClassRefs in Object's constant table before executing it;
      # merely having an entry in @classes is not a Ruby constant binding.
      root_constants=(@classes.fetch('Object')['constants'] ||= {})
      @classes.each do |name,entry|
        next unless (entry['builtin'] || %w[Class Chiburu Host].include?(name)) && /\A[A-Z]\w*\z/.match?(name)
        next if entry['removed_constant']
        root_constants[name] ||= class_value(name)
      end
      file_constants=@classes.fetch('File').fetch('constants',{})
      file_constants['SEPARATOR'] ||= string_core_value('/')
      file_constants['ALT_SEPARATOR'] = nil unless file_constants.key?('ALT_SEPARATOR')
      # File.open consumers (notably logger) inspect these constants even when
      # the guest deliberately has no filesystem implementation. Mirror the
      # active CRuby's File::Constants metadata so the values match the host
      # platform instead of baking in POSIX flag numbers.
      %w[RDONLY WRONLY RDWR APPEND CREAT EXCL TRUNC NOCTTY NONBLOCK BINARY
         SYNC DSYNC RSYNC NOFOLLOW NOATIME DIRECT TMPFILE].each do |name|
        next unless File::Constants.const_defined?(name, false)
        file_constants[name] ||= File::Constants.const_get(name, false)
      end
      @classes['File']['constants']=file_constants
      prior_methods=@methods.dup
      reopened=@classes.transform_values{|entry|entry['reopened']}
      execute(offset,class_value('Object'),[])
      @installed_core_methods ||= {}
      @methods.each{|name,id|@installed_core_methods[name]=id unless prior_methods[name]==id}
      # Mutex is implemented by Chiburu's core RITE but its instance state is
      # carried by the native value codec. Mark that reopened core class so the
      # snapshot validator can distinguish it from an arbitrary guest class.
      @classes['Mutex']['builtin']=true if @classes['Mutex']
      @classes.each{|name,entry|reopened[name] ? entry['reopened']=reopened[name] : entry.delete('reopened') if entry['builtin']}
      @classes.each do |name,entry|
        next unless (entry['builtin'] || %w[Class Chiburu Host].include?(name)) && /\A[A-Z]\w*\z/.match?(name)
        next if entry['removed_constant']
        (@classes['Object']['constants'] ||= {})[name] ||= class_value(name)
      end
      if @classes['Encoding']
        constants=(@classes['Encoding']['constants'] ||= {})
        constants['UndefinedConversionError'] ||= class_value('Encoding::UndefinedConversionError')
        constants['InvalidByteSequenceError'] ||= class_value('Encoding::InvalidByteSequenceError')
      end
      if @rite.records.any?{|record|record[:symbols].include?('RUBY_VERSION')}
        # This guest models CRuby 4.0.0 regardless of the host tool Ruby.
        (@classes['Object']['constants'] ||= {})['RUBY_VERSION'] ||= string_core_value('4.0.0')
      end
      # Identify the executing implementation separately from the Ruby
      # language compatibility target. This is a guest core constant, so its
      # existence does not depend on whether this particular source bundle
      # happens to mention it.
      (@classes['Object']['constants'] ||= {})['RUBY_ENGINE'] ||= string_core_value('chiburu')
      # ENV is a dedicated guest facade, not a Hash and never inherits the
      # host process environment. The explicit build mapping is retained with
      # the facade for initialization reads and snapshot provenance.
      env_constants = (@classes['Object']['constants'] ||= {})
      unless env_constants.key?('ENV')
        @guest_environment_ref = allocate('Instance', 'class'=>'Object', 'ivars'=>{},
          'guest_environment'=>'initial-v1', 'environment_values'=>@guest_environment_values.dup)
        env_constants['ENV'] = @guest_environment_ref
      end
      self
    end

    def configure_guest_environment(values)
      raise ArgumentError, 'guest environment must be configured before core installation' if @installed_core_roots
      @guest_environment_values = values.dup
      self
    end

    def execute(id,self_value,arguments,**options)
      value=core_object(self_value)
      owner=@record_owners[id] || (value && (value['kind']=='ClassRef' ? value['name'] : value['class'])) || 'Object'
      @definition_frames << owner
      @execution_ids << id
      @execution_receivers << self_value
      @execution_closures << options[:closure]
      @execution_arguments ||= []
      @execution_arguments << arguments
      super
    ensure
      @execution_arguments&.pop
      @execution_receivers.pop
      @execution_closures.pop
      @definition_frames.pop
      @execution_ids.pop
    end

    # Preserve the selected owner+selector while executing a method. An IREP
    # can be registered under several owners (notably prepended modules), so
    # SUPER must follow the active dispatch entry rather than reverse-searching
    # a global IREP table.
    def execute_guest_method_entry(key,id,self_value,arguments,closure:nil,block:nil,keywords:[],ruby2_keywords:nil)
      @execution_method_entries ||= []
      @execution_method_names ||= []
      @execution_method_body_closures ||= []
      @execution_method_entries << key
      @execution_method_names << @method_definition_names.fetch(key,key.split('#',2).last)
      @execution_method_body_closures << closure
      body_id=@methods[key]
      (@execution_method_ruby2_keywords ||= []) << (ruby2_keywords.nil? ? (!!@method_ruby2_keywords[key] || !!@irep_ruby2_keywords[body_id]) : !!ruby2_keywords)
      execute(id,self_value,arguments,closure:closure,block:block,keywords:keywords)
    ensure
      @execution_method_ruby2_keywords&.pop
      @execution_method_body_closures.pop
      @execution_method_names.pop
      @execution_method_entries.pop
    end

    def definition_invoke_hook(owner,name,receiver,arguments,block:nil,keywords:[])
      entry=owner && lookup_instance_method_entry(owner,name)
      return nil unless entry
      key,id,closure=entry
      execute_guest_method_entry(key,id,receiver,arguments,closure:closure,block:block,keywords:keywords)
    end

    def register_guest_method(owner,selector,id)
      core_mutable!(@classes[owner]) if @classes[owner]
      @record_owners[id] ||= owner
      @record_nesting[id] ||= @record_nesting.fetch(@execution_ids.last,[]).dup
      @method_native_aliases.delete(owner+'#'+selector)
      @method_closures.delete(owner+'#'+selector)
      @method_ruby2_keywords.delete(owner+'#'+selector)
      @next_method_definition_token+=1
      @method_definition_tokens[owner+'#'+selector]=@next_method_definition_token
      @method_definition_names[owner+'#'+selector]=selector
      @classes[owner]&.fetch('undefined_methods',[])&.delete(selector)
      @classes[owner]&.fetch('removed_native_methods',[])&.delete(selector)
      super
      attached_owner=@classes.dig(owner,'singleton_of')
      hook_name=attached_owner ? 'singleton_method_added' : 'method_added'
      singleton_owner=attached_owner ? owner : nil
      if !attached_owner
        candidate=owner;seen={}
        while candidate && !seen[candidate]
          seen[candidate]=true
          candidate_singleton=@classes.dig(candidate,'singleton_class')
          if candidate_singleton && lookup_instance_method(candidate_singleton,hook_name)
            singleton_owner=candidate_singleton;break
          end
          parent_id=@classes.dig(candidate,'super');candidate=@classes.find{|_,klass|klass['id']==parent_id}&.first
        end
      end
      unless selector==hook_name
        hook=singleton_owner && lookup_instance_method(singleton_owner,hook_name)
        if hook
          target=attached_owner.is_a?(String) ? class_value(attached_owner) : attached_owner
          definition_invoke_hook(singleton_owner,hook_name,target || class_value(owner),[intern_symbol(selector)])
        end
      end
      visibility_register_default_module_function(owner,selector,id) if respond_to?(:visibility_register_default_module_function,true)
    end

    def initialization_closure_reachable?(id,visited={})
      return true if @rite.records.fetch(id)[:instructions].any?{|i|%w[MODULE ALIAS UNDEF SDEF SCLASS SETGV GETGV SETCV GETCV GETMCNST SETMCNST SUPER ARGARY].include?(i[:op])}
      super
    end

    def class_value(name)
      @class_values ||= {}
      @class_values[name] ||= allocate('ClassRef','name'=>name,'frozen'=>false)
    end

    def definition_display_name(name)
      entry=@classes[name] || {}
      entry['display_name'] || (entry['anonymous'] ? nil : name)
    end

    def core_class(value)
      if (object=core_object(value)) && object['kind']=='ClassRef'
        return @classes.dig(object['name'],'module') ? 'Module' : 'Class'
      end
      super
    end

    def definition_singleton(receiver)
      return core_class(receiver) if receiver.nil? || receiver==true || receiver==false
      object=core_object(receiver)
      core_error('TypeError',"can't define singleton") unless object && object['kind']!='Float'
      target=object['kind']=='ClassRef' ? @classes.fetch(object['name']) : object
      if target['singleton_class']
        @classes[target['singleton_class']]['frozen']=true if target['frozen'] && @classes[target['singleton_class']]
        return target['singleton_class']
      end
      if object['kind']=='ClassRef'
        name="SingletonClass:#{object['name']}"
        parent_name=@classes.find{|_,entry|entry['id']==target['super']}&.first
        parent=parent_name ? definition_singleton(class_value(parent_name)) : 'Class'
      else
        name="SingletonObject:#{object['id']}";parent=object['class'] || object['kind']
      end
      @classes[name]={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'singleton_of'=>object['kind']=='ClassRef' ? object['name'] : receiver,'frozen'=>!!target['frozen']}
      target['singleton_class']=name
      name
    end

    def definition_variable_owner
      owner=definition_owner
      while (attached=@classes.dig(owner,'singleton_of')).is_a?(String)
        owner=attached
      end
      owner
    end

    def initializer_closure(frame,child,strict)
      @record_owners[child] ||= definition_owner
      @record_nesting[child] ||= @record_nesting.fetch(@execution_ids.last,[]).dup
      super
    end

    def definition_owner
      @definition_frames.last || 'Object'
    end

    # Kernel#block_given? is lexically scoped in a block/lambda body.  Looking
    # only at the current closure frame loses the method's incoming block.
    def definition_block_given?
      frame=(@initializer_frames || []).last
      return false unless frame
      return !!frame[:block] unless frame[:closure]
      env=obj(frame[:closure])['env']
      while env
        owner=(@initializer_frames || []).reverse.find{|candidate|candidate[:env] && candidate[:env]['ref']==env['ref']}
        return !!owner[:block] if owner
        env=obj(env)['parent']
      end
      false
    end

    def definition_ancestors(owner,seen={})
      return [] unless owner && @classes[owner] && !seen[owner]
      seen[owner]=true
      entry=@classes.fetch(owner)
      # A module is unique within one class's local ancestor chain, but can
      # appear again after crossing to a superclass (Ruby keeps that class's
      # own prepend chain intact).
      local=entry.fetch('prepends',[]).flat_map{|name|definition_ancestors(name,seen)}+[owner]+entry.fetch('includes',[]).flat_map{|name|definition_ancestors(name,seen)}
      parent=@classes.find{|_,c|c['id']==entry['super']}&.first
      local+definition_ancestors(parent,{})
    end

    def definition_native_ancestor?(owner,base,seen={})
      return false unless owner && @classes[owner] && !seen[owner]
      seen[owner]=true
      entry=@classes.fetch(owner)
      return true if entry['native_base']==base || definition_ancestors(owner).include?(base)
      parent=@classes.find{|_,klass|klass['id']==entry['super']}&.first
      definition_native_ancestor?(parent,base,seen)
    end

    def lookup_instance_method(owner,name)
      definition_ancestors(owner).each do |ancestor|
        return nil if @classes[ancestor].fetch('undefined_methods',[]).include?(name)
        # remove_method removes only this owner's entry.  Lookup continues in
        # ancestors; only undef_method installs a lookup barrier.
        next if @classes[ancestor].fetch('removed_native_methods',[]).include?(name)
        return @methods[ancestor+'#'+name] if @methods.key?(ancestor+'#'+name)
        return nil if @method_native_aliases.key?(ancestor+'#'+name)
      end
      nil
    end

    def native_method_defined_at?(owner,name)
      !@classes[owner].fetch('removed_native_methods',[]).include?(name) &&
        (NATIVE_DEFINITION_METHODS.fetch(owner,[]).include?(name) || @classes[owner].fetch('native_methods',[]).include?(name))
    end

    def closed_guest_method(owner,name)
      lookup_instance_method(owner,name)
    end

    def definition_scope_name(scope=nil)
      return definition_variable_owner if scope.nil?
      object=core_object(scope)
      core_error('TypeError','scope must be a class/module') unless object && object['kind']=='ClassRef' && @classes.key?(object['name'])
      owner=object['name']
      while (attached=@classes.dig(owner,'singleton_of')).is_a?(String)
        owner=attached
      end
      owner
    end

    def definition_name(name,scope=nil)
      owner=definition_scope_name(scope)
      owner=='Object' ? name : owner+'::'+name
    end

    def definition_module(name,scope=nil)
      name=definition_name(name,scope)
      qualified=name
      owner=qualified.rpartition('::').first
      owner='Object' if owner.empty?
      short=qualified.rpartition('::').last
      constants=@classes.dig(owner,'constants') if @classes.key?(owner)
      constant=constants[short] if constants&.key?(short)
      constant_object=core_object(constant)
      if constant && (!constant_object || constant_object['kind']!='ClassRef' || !@classes.dig(constant_object['name'],'module') || definition_display_name(constant_object['name'])!=qualified)
        core_error('TypeError',"#{qualified} is not a module")
      end
      name=constant_object['name'] if constant_object
      name="#{qualified}:generation#{@classes.values.map{|entry|entry['id']}.max+1}" if !constant_object && @classes.dig(name,'removed_constant')
      entry=@classes[name]
      core_error('TypeError',"#{qualified} is not a module") if entry && !entry['module']
      @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>nil,'module'=>true}
      @classes[name]['display_name']=qualified if name!=qualified
      intern_symbol(qualified)
      @classes[name].delete('removed_constant')
      value=class_value(name)
      definition_constant_set(owner.empty? ? 'Object' : owner,short,value)
      value
    end

    def definition_class(name,scope,superclass)
      name=definition_name(name,scope)
      qualified=name
      owner=qualified.rpartition('::').first
      owner='Object' if owner.empty?
      short=qualified.rpartition('::').last
      constants=@classes.dig(owner,'constants') if @classes.key?(owner)
      constant=constants[short] if constants&.key?(short)
      if constant
        constant_object=core_object(constant)
        core_error('TypeError',"#{qualified} is not a class") unless constant_object && constant_object['kind']=='ClassRef' && !@classes.dig(constant_object['name'],'module') && definition_display_name(constant_object['name'])==qualified
        name=constant_object['name']
      elsif @classes.dig(name,'removed_constant')
        name="#{qualified}:generation#{@classes.values.map{|entry|entry['id']}.max+1}"
      end
      requested_parent=nil
      unless superclass.nil?
        parent_object=core_object(superclass)
        core_error('TypeError','superclass must be a Class') unless parent_object && parent_object['kind']=='ClassRef' && @classes.key?(parent_object['name']) && !@classes.dig(parent_object['name'],'module')
        requested_parent=parent_object['name']
        core_error('TypeError','superclass mismatch') if requested_parent==name
      end
      if @classes.key?(name)
        core_error('TypeError',"#{name} is not a class") if @classes[name]['module']
        if requested_parent
          current_parent=@classes.find{|_,entry|entry['id']==@classes[name]['super']}&.first
          core_error('TypeError','superclass mismatch') unless current_parent==requested_parent
        end
        @classes[name]['reopened']=true
      else
        parent=requested_parent ? @classes.fetch(requested_parent).fetch('id') : 1
        @classes[name]={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>parent}
        parent_name=@classes.find{|_,entry|entry['id']==parent}&.first
        # The subclass's singleton class inherits the superclass singleton
        # class. Materialize that chain before looking up inherited so hooks
        # defined on an ancestor class fire for grandchildren too.
        hook_owner=parent_name ? definition_singleton(class_value(parent_name)) : 'Class'
        hook=lookup_instance_method(hook_owner,'inherited')
        definition_invoke_hook(hook_owner,'inherited',class_value(parent_name),[class_value(name)]) if hook
      end
      value=class_value(name)
      @classes[name]['display_name']=qualified if name!=qualified
      intern_symbol(qualified)
      @classes[name].delete('removed_constant')
      definition_constant_set(owner,short,value)
      value
    end

    def definition_execute_class(child,receiver)
      owner=obj(receiver).fetch('name')
      previous=@record_nesting.fetch(@execution_ids.last,[])
      if (attached=@classes.dig(owner,'singleton_of')).is_a?(String)
        @record_nesting[child]=previous.include?(attached) ? previous.dup : [attached]+previous
      else
        @record_nesting[child]=[owner]+previous
      end
      execute(child,receiver,[])
    end

    # Class.new's block is a class body for method-definition purposes. The
    # closure was created in its lexical parent, so temporarily override the
    # retained owner/nesting while that body executes, then restore the
    # closure's original lexical metadata.
    def definition_execute_class_closure(closure,receiver,owner,arguments)
      code=obj(closure)
      child=code.fetch('irep')
      previous_owner=@record_owners[child]
      previous_nesting=@record_nesting[child]
      lexical=@record_nesting.fetch(child,@record_nesting.fetch(@execution_ids.last,[]))
      @record_owners[child]=owner
      @record_nesting[child]=lexical.dup
      execute(child,receiver,arguments,closure:closure,visibility_scope_new:true)
    ensure
      previous_owner.nil? ? @record_owners.delete(child) : @record_owners[child]=previous_owner
      previous_nesting.nil? ? @record_nesting.delete(child) : @record_nesting[child]=previous_nesting
    end

    def definition_undef(owner,name)
      core_error('NameError',"undefined method `#{name}'") unless definition_ancestors(owner).any?{|ancestor|@methods.key?(ancestor+'#'+name) || @method_native_aliases.key?(ancestor+'#'+name) || native_method_defined_at?(ancestor,name)}
      @methods.delete(owner+'#'+name);@method_native_aliases.delete(owner+'#'+name);@method_closures.delete(owner+'#'+name);@method_ruby2_keywords.delete(owner+'#'+name);@method_definition_tokens.delete(owner+'#'+name)
      (@classes[owner]['undefined_methods'] ||= []) << name
      nil
    end

    def definition_ivars(receiver)
      value=obj(receiver)
      if value['kind']=='ClassRef'
        @classes.fetch(value['name'])['ivars'] ||= {}
      else
        value['ivars'] ||= {}
      end
    end

    def definition_copy_singleton(source,copy)
      original=core_object(source)
      source_name=original && original['singleton_class']
      return unless source_name
      source_class=@classes.fetch(source_name)
      target=core_object(copy)
      target_name="SingletonObject:#{target['id']}"
      return if @classes.key?(target_name)
      clone=Marshal.load(Marshal.dump(source_class))
      clone['id']=(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1
      clone['singleton_of']=copy
      @classes[target_name]=clone
      target['singleton_class']=target_name
      prefix=source_name+'#';target_prefix=target_name+'#'
      @methods.to_a.each{|key,value|@methods[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
      @method_native_aliases.to_a.each do |key,value|
        next unless key.start_with?(prefix)
        alias_copy=Marshal.load(Marshal.dump(value));alias_copy['owner']=target_name if alias_copy['owner']==source_name
        @method_native_aliases[target_prefix+key.delete_prefix(prefix)]=alias_copy
      end
      @method_visibility.to_a.each{|key,value|@method_visibility[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
      @method_closures.to_a.each{|key,value|@method_closures[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
      @method_definition_names.to_a.each{|key,value|@method_definition_names[target_prefix+key.delete_prefix(prefix)]=key.delete_prefix(prefix) if key.start_with?(prefix)}
      @method_definition_tokens.to_a.each{|key,value|@method_definition_tokens[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
      @method_ruby2_keywords.to_a.each{|key,value|@method_ruby2_keywords[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
      @object_graph_used=true
      target_name
    end

    # Class and Module objects store singleton methods on a class entry keyed
    # by the class name. Give a duplicated class/module its own table.
    def definition_copy_class_singleton(source_name,target_name,preserve_frozen:)
      source_singleton=@classes.dig(source_name,'singleton_class')
      return unless source_singleton && @classes[source_singleton]
      target_singleton="SingletonClass:#{target_name}"
      copied=Marshal.load(Marshal.dump(@classes.fetch(source_singleton)))
      copied.delete('frozen') unless preserve_frozen
      copied['id']=(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1
      copied['singleton_of']=target_name
      @classes[target_singleton]=copied
      @classes[target_name]['singleton_class']=target_singleton
      source_prefix=source_singleton+'#';target_prefix=target_singleton+'#'
      @methods.to_a.each{|key,value|@methods[target_prefix+key.delete_prefix(source_prefix)]=value if key.start_with?(source_prefix)}
      @method_native_aliases.to_a.each do |key,value|
        next unless key.start_with?(source_prefix)
        copied=Marshal.load(Marshal.dump(value));copied['owner']=target_singleton if copied['owner']==source_singleton
        @method_native_aliases[target_prefix+key.delete_prefix(source_prefix)]=copied
      end
      @method_visibility.to_a.each{|key,value|@method_visibility[target_prefix+key.delete_prefix(source_prefix)]=value if key.start_with?(source_prefix)}
      @method_closures.to_a.each{|key,value|@method_closures[target_prefix+key.delete_prefix(source_prefix)]=value if key.start_with?(source_prefix)}
      @method_definition_names.to_a.each{|key,value|@method_definition_names[target_prefix+key.delete_prefix(source_prefix)]=key.delete_prefix(source_prefix) if key.start_with?(source_prefix)}
      @method_definition_tokens.to_a.each{|key,value|@method_definition_tokens[target_prefix+key.delete_prefix(source_prefix)]=value if key.start_with?(source_prefix)}
      @method_ruby2_keywords.to_a.each{|key,value|@method_ruby2_keywords[target_prefix+key.delete_prefix(source_prefix)]=value if key.start_with?(source_prefix)}
      target_singleton
    end

    def definition_write_ivar(receiver,name,value)
      object=obj(receiver)
      core_mutable!(object['kind']=='ClassRef' ? @classes.fetch(object['name']) : object)
      definition_ivars(receiver)[name]=value
    end

    def definition_class_variable(name,value=nil,write:false)
      owner=definition_variable_owner
      ancestors=definition_ancestors(owner)
      # A module's class-variable binding becomes visible ahead of the class
      # binding when that module is included. Preserve ancestor order within
      # each group while allowing the included module entry to win.
      module_ancestors, class_ancestors=ancestors.partition{|ancestor|@classes[ancestor]['module']}
      module_binding=module_ancestors.find{|ancestor|@classes[ancestor].fetch('class_variables',{}).key?(name)}
      class_binding=class_ancestors.find{|ancestor|@classes[ancestor].fetch('class_variables',{}).key?(name)}
      if module_binding && class_binding
        core_error('RuntimeError',"class variable #{name} of #{class_binding} is overtaken by #{module_binding}")
      end
      entry=(module_ancestors+class_ancestors).find{|ancestor|@classes[ancestor].fetch('class_variables',{}).key?(name)} || owner
      klass=@classes.fetch(entry)
      if write
        core_mutable!(klass)
        (klass['class_variables'] ||= {})[name]=value
      else
        core_error('NameError',"uninitialized class variable #{name} in #{owner}") unless klass.fetch('class_variables',{}).key?(name)
        klass['class_variables'][name]
      end
    end

    def definition_class_module_text(name)
      entry=@classes.fetch(name)
      if (attached=entry['singleton_of'])
        value=attached.is_a?(String) ? class_value(attached) : attached
        object=core_object(value)
        text=object && object['kind']=='ClassRef' ? definition_class_module_text(object['name']) : "#<#{core_class(value)}:0x#{object.fetch('id').to_s(16)}>"
        return "#<Class:#{text}>"
      end
      return "#<#{entry['module'] ? 'Module' : 'Class'}:0x#{entry['id'].to_s(16)}>" if entry['anonymous']
      parent,separator,short=name.rpartition('::')
      return name if separator.empty?
      parent_text=@classes.key?(parent) ? definition_class_module_text(parent) : parent
      parent_text+'::'+short
    end

    def definition_constant(name,value)
      definition_constant_set(definition_variable_owner,name,value)
    end

    def definition_constant_set(owner,name,value)
      qualified=owner=='Object' ? name : owner+'::'+name
      if (object=core_object(value)) && object['kind']=='ClassRef'
        original=object['name']
        if original!=qualified && @classes.dig(original,'anonymous')
          if @classes.key?(qualified)
            @classes[original]['anonymous']=false
            @classes[original]['display_name']=qualified
            intern_symbol(qualified)
            return (@classes.fetch(owner)['constants'] ||= {})[name]=value
          end
          rename={original=>qualified}
          @classes.keys.each{|entry|rename[entry]=qualified+entry.delete_prefix(original) if entry.start_with?(original+'::')}
          rename.each do |from,to|
            @classes[to]=@classes.delete(from)
            @classes[to]['display_name']=to if @classes[to].key?('display_name')
          end
          @classes[qualified].delete('anonymous')
          @classes[qualified]['display_name']=qualified
          intern_symbol(qualified)
          [@methods,@method_closures,@method_native_aliases,@method_visibility,@method_definition_names,@method_definition_tokens,@method_ruby2_keywords].each do |table|
            table.to_a.each do |key,value|
              method_owner,separator,selector=key.partition('#')
              next if separator.empty? || !rename.key?(method_owner)
              new_key=rename.fetch(method_owner)+'#'+selector
              table[new_key]=table.delete(key)
              value['owner']=rename.fetch(value['owner']) if value.is_a?(Hash) && rename.key?(value['owner'])
            end
          end
          @record_owners.transform_values!{|entry|rename.fetch(entry,entry)}
          @definition_frames.map!{|entry|rename.fetch(entry,entry)}
          @visibility_frames.each{|entry|entry['owner']=rename.fetch(entry['owner'],entry['owner'])}
          @record_nesting.each_value{|entries|entries.map!{|entry|rename.fetch(entry,entry)}}
          @classes.each_value do |entry|
            entry['singleton_of']=rename.fetch(entry['singleton_of'],entry['singleton_of']) if entry['singleton_of'].is_a?(String)
            %w[includes prepends].each{|field|entry[field].map!{|name|rename.fetch(name,name)} if entry[field]}
          end
          @class_values.to_a.each{|key,cached|@class_values[rename.fetch(key,key)]=@class_values.delete(key) if rename.key?(key)}
          @heap.each_value do |entry|
            entry['name']=rename.fetch(entry['name'],entry['name']) if entry['kind']=='ClassRef'
            entry['class']=rename.fetch(entry['class'],entry['class']) if entry['class'].is_a?(String)
            entry['owner']=rename.fetch(entry['owner'],entry['owner']) if entry['kind']=='VisibilityScope'
          end
        end
      end
      (@classes.fetch(owner)['constants'] ||= {})[name]=value
    end

    def capture_scalar_constant(record,ins,name,value)
      if record[:id]==0 && definition_owner=='Object' && (value.nil? || value==true || value==false)
        super
      else
        definition_constant(name,value)
      end
    end

    def captured_guest_constant(record,ins,name)
      @record_nesting.fetch(@execution_ids.last,[]).each do |owner|
        # SingletonClass:* is a dispatch identity, not a source constant
        # namespace. SDEF bodies retain their enclosing lexical owners below.
        next if owner.start_with?('SingletonClass:') || owner.start_with?('SingletonObject:')
        # A class-table entry can outlive its constant (remove_const), and
        # singleton dispatch names are not source namespaces. Only return a
        # class value when the lexical namespace still owns that constant.
        constant=@classes.dig(owner,'constants')
        next unless constant && constant.key?(name)
        value=constant[name]
        object=core_object(value)
        return value if object && object['kind']=='ClassRef'
      end
      lexical_owner=definition_variable_owner
      singleton_owner=@classes.dig(lexical_owner,'singleton_class')
      nesting=@record_nesting.fetch(@execution_ids.last,[])
      lexical_paths=[]
      current=lexical_owner
      while current && !current.empty?
        lexical_paths << current
        current=current.rpartition('::').first
        current=nil if current.empty?
      end
      search_owners=(nesting+[definition_owner,lexical_owner,singleton_owner]+lexical_paths).compact.uniq.flat_map{|owner|definition_ancestors(owner)}.uniq
      search_owners.each do |owner|
        values=@classes[owner].fetch('constants',{})
        return values[name] if values.key?(name)
      end
      return @classes['Object']['constants'][name] if @classes.dig('Object','constants')&.key?(name)
      super
    end

    def definition_constant_lookup(owner,name,inherit=true)
      chain=inherit ? definition_ancestors(owner) : [owner]
      chain.each do |candidate|
        constants=@classes[candidate].fetch('constants',{})
        return [true,constants[name]] if constants.key?(name)
      end
      [false,nil]
    end

    def definition_constant_declared?(owner, name)
      @classes.fetch(owner).fetch('constants', {}).key?(name)
    end

    def definition_constant_present?(owner, name, inherit)
      owners = inherit ? definition_ancestors(owner) : [owner]
      owners.any? { |candidate| definition_constant_declared?(candidate, name) }
    end

    def definition_constant_lookup_details(owner,name,inherit=true)
      found,value=definition_constant_lookup(owner,name,inherit)
      return [false,nil,nil] unless found
      chain=inherit ? definition_ancestors(owner) : [owner]
      resolved=chain.find{|candidate|@classes[candidate].fetch('constants',{}).key?(name)}
      [true,value,resolved]
    end

    def definition_constant_path(receiver,text,inherit=true,visibility_check:false)
      absolute=text.start_with?('::')
      parts=text.sub(/\A::/,'').split('::')
      core_error('NameError',"wrong constant name #{text}") if parts.empty? || parts.any?{|part|! /\A[A-Z]\w*\z/u.match?(part)}
      current=absolute ? 'Object' : core_object(receiver)&.[]('name')
      parts.each_with_index do |part,index|
        found,value,resolved=definition_constant_lookup_details(current,part,index==parts.length-1 ? inherit : true)
        unless found
          return definition_const_missing(class_value(current),current,part) if index==parts.length-1
          core_error('NameError',"uninitialized constant #{current}::#{part}")
        end
        if visibility_check && @classes[resolved].fetch('private_constants',[]).include?(part)
          core_error('NameError',"private constant #{definition_class_module_text(resolved)}::#{part} referenced")
        end
        return value if index==parts.length-1
        next_object=core_object(value)
        core_error('TypeError',"#{current}::#{part} is not a class/module") unless next_object && next_object['kind']=='ClassRef'
        current=next_object['name']
      end
    end

    def definition_const_missing(receiver,owner,name)
      singleton=@classes.dig(owner,'singleton_class')
      hook=singleton && lookup_instance_method(singleton,'const_missing')
      return definition_invoke_hook(singleton,'const_missing',receiver,[intern_symbol(name)]) if hook
      core_error('NameError',"uninitialized constant #{owner}::#{name}")
    end

    def definition_constant_selector(value,record,ins)
      name=method_value_selector(value,record,ins)
      core_error('NameError',"wrong constant name #{name}") unless /\A[A-Z]\w*\z/u.match?(name)
      name
    rescue Unsupported
      core_error('TypeError','constant name must be String or Symbol')
    end

    def definition_receiver_description(receiver)
      object=core_object(receiver)
      return definition_class_module_text(object['name']) if object && object['kind']=='ClassRef'
      return 'nil' if receiver.nil?
      return receiver.to_s if receiver==true || receiver==false
      klass=core_class(receiver)
      "an instance of #{@classes.dig(klass,'display_name') || klass}"
    end

    def definition_visibility!(receiver,owner,name,record,ins)
      implicit=@implicit_private_conversion
      return if implicit && implicit[0]==receiver && implicit[1]==name
      return unless ins
      return if @definition_private_send || !%w[SEND SEND0 SENDB].include?(ins[:op])
      visibility=definition_effective_method_visibility(receiver,owner,name)
      if visibility=='private'
        target=ins[:args][0]
        prior=record[:instructions].reverse.find{|entry|entry[:pc]<ins[:pc] && entry[:args][0]==target}
        return if prior && prior[:op]=='LOADSELF'
        core_error('NoMethodError',"private method '#{name}' called for #{definition_receiver_description(receiver)}")
      elsif visibility=='protected'
        caller=@visibility_frames.last && core_object(@visibility_frames.last['self'])
        klass=caller && (caller['class'] || caller['kind'])
        core_error('NoMethodError',"protected method '#{name}' called for #{definition_receiver_description(receiver)}") unless definition_ancestors(klass).include?(owner)
      end
    end

    def definition_method_visibility_on_owner(owner,name)
      definition_ancestors(owner).each do |candidate|
        break if @classes[candidate].fetch('undefined_methods',[]).include?(name)
        key=candidate+'#'+name
        return @method_visibility[key] if @method_visibility.key?(key)
      end
      'public'
    end

    # A visibility-only singleton entry can shadow an inherited class method
    # without replacing its body. Resolve visibility along the same receiver
    # ancestry used for dispatch, stopping at an undef barrier.
    def definition_effective_method_visibility(receiver,method_owner,name)
      object=core_object(receiver)
      lookup_owner=if object && object['kind']=='ClassRef'
        singleton=@classes.dig(object['name'],'singleton_class')
        unless singleton
          parent=@classes.dig(object['name'],'super')
          while parent
            ancestor=@classes.find{|_,entry|entry['id']==parent}&.first
            break unless ancestor
            singleton=@classes.dig(ancestor,'singleton_class')
            break if singleton
            parent=@classes.dig(ancestor,'super')
          end
        end
        singleton || 'Class'
      elsif object
        object['singleton_class'] || object['class'] || object['kind']
      else
        core_class(receiver)
      end
      lookup_owner ? definition_method_visibility_on_owner(lookup_owner,name) : @method_visibility.fetch(method_owner+'#'+name,'public')
    end

    def definition_exception_class?(owner)
      definition_ancestors(owner).include?('Exception')
    end

    def definition_name_error(message,name=nil)
      error=initializer_exception('NameError',message)
      obj(error.value)['name']=intern_symbol(name) if name
      raise error
    end

    def definition_known_method?(receiver,name)
      owner=core_class(receiver)
      return true if definition_ancestors(owner).any? do |ancestor|
        @methods.key?(ancestor+'#'+name) || @method_native_aliases.key?(ancestor+'#'+name) ||
          native_method_defined_at?(ancestor,name)
      end
      # The host method table provides a conservative guard for Ruby core APIs
      # that this guest profile does not yet implement. It is queried only for
      # method existence, never to execute host behavior.
      host_class=Object.const_get(owner,false) rescue Object
      selector=name.to_sym
      host_class.method_defined?(selector) || host_class.private_method_defined?(selector) || host_class.protected_method_defined?(selector)
    rescue NameError, TypeError
      false
    end

    def definition_super(record,receiver,arguments,block:nil,keywords:[])
      active_closure=@execution_closures&.last
      closure_object=active_closure.is_a?(Hash) && active_closure.key?('ref') ? obj(active_closure) : nil
      method_body_closure=@execution_method_body_closures&.last
      method_body_ref=method_body_closure.is_a?(Hash) && method_body_closure.key?('ref') ? method_body_closure['ref'] : nil
      active_ref=active_closure.is_a?(Hash) ? active_closure['ref'] : nil
      lexical_super=closure_object && closure_object['defined_super_method_entry'] && active_ref != method_body_ref
      key=lexical_super ? closure_object['defined_super_method_entry'] : (@execution_method_entries || []).last
      core_error('NoMethodError','super called outside of method') unless key
      owner,name=key.split('#',2)
      name=closure_object['defined_super_method_name'] if lexical_super && closure_object['defined_super_method_name']
      actual=core_object(receiver)
      klass=actual && actual['kind']=='ClassRef' ? (@classes.dig(actual['name'],'singleton_class') || definition_singleton(receiver)) : (actual && actual['singleton_class'] || core_class(receiver))
      hidden={};aliases={}
      definition_ancestors(klass).each do |ancestor|
        lookup=ancestor+'#'+name
        hidden[lookup]=@methods.delete(lookup) if @methods.key?(lookup)
        aliases[lookup]=@method_native_aliases.delete(lookup) if @method_native_aliases.key?(lookup)
        break if ancestor==owner
      end
      core_error('NoMethodError','undefined method via method_missing') if name=='method_missing' && !lookup_instance_method(klass,name)
      return nil if name=='initialize' && !lookup_instance_method(klass,name) && arguments.empty?
      # `super` is an implicit call and is allowed to reach private methods.
      # Keep ordinary explicit sends subject to visibility checks, but relax
      # the next implementation only for the duration of this super dispatch.
      method_visibility_key=nil
      visibility_was=nil
      chain=definition_ancestors(klass)
      owner_index=chain.index(owner)
      if owner_index
        next_owner=chain[(owner_index+1)..].find{|ancestor|@methods.key?(ancestor+'#'+name)}
        if next_owner
          method_visibility_key=next_owner+'#'+name
          visibility_was=@method_visibility[method_visibility_key]
          @method_visibility[method_visibility_key]='public'
        end
        unless next_owner || chain[(owner_index+1)..].to_a.any?{|ancestor|native_method_defined_at?(ancestor,name) || @methods.key?(ancestor+'#method_missing')}
          error=initializer_exception('NoMethodError',"super: no superclass method '#{name}' for #{definition_receiver_description(receiver)}")
          obj(error.value)['name']=intern_symbol(name)
          obj(error.value)['receiver']=receiver
          raise error
        end
      end
      dispatch(receiver,name,arguments,record,{op:'SUPER',pc:-1},block:block,keywords:keywords)
    ensure
      if method_visibility_key
        visibility_was ? @method_visibility[method_visibility_key]=visibility_was : @method_visibility.delete(method_visibility_key)
      end
      @methods.merge!(hidden || {});@method_native_aliases.merge!(aliases || {})
    end

    def definition_raise(arguments)
      core_arity!(arguments,0..3)
      if arguments.empty?
        current=@global_variables['$!']
        return definition_raise([current]) if current
        raise initializer_exception('RuntimeError','')
      end
      first=arguments[0];value=core_object(first)
      if value && value['kind']=='String'
        raise initializer_exception('RuntimeError',[value['bytes']].pack('H*'))
      end
      if value && value['kind']=='ClassRef' && definition_exception_class?(value['name'])
        first=definition_exception(value['name'],arguments.length>1 ? arguments[1] : nil,explicit:arguments.length>1)
        value=obj(first)
      elsif value && value['kind']=='GuestException'
        if arguments.length>1
          first=definition_exception(value['class'],arguments[1],explicit:true)
          value=obj(first)
        end
      else
        core_error('TypeError','exception class/object expected')
      end
      value['backtrace']=arguments[2] if arguments.length>2
      raise GuestVM::GuestRaised.new(first,value['class'],[obj(value['message'])['bytes']].pack('H*'))
    end

    def definition_exception(owner,message=nil,explicit:false)
      text=message.nil? ? core_string(owner) : core_object(message)&.[]('kind')=='String' ? message : core_send(message,'to_s')
      allocate('GuestException','class'=>owner,'message'=>text,'explicit_message'=>explicit,'name'=>nil,'args'=>nil,'receiver'=>nil,'cause'=>nil,'backtrace'=>nil)
    end

    def definition_ivar_name(value,record,ins)
      name=method_value_selector(value,record,ins)
      core_error('NameError',"`#{name}' is not allowed as an instance variable name") unless /\A@[^\W\d]\w*\z/u.match?(name)
      name
    rescue Unsupported
      core_error('TypeError','instance variable name must be String or Symbol')
    end

    def definition_accessor(owner,name,writer)
      selector=name+(writer ? '=' : '')
      id=@rite.records.length
      code=[{op:'ENTER',args:[writer ? (1<<18) : 0]}]
      code << {op:writer ? 'SETIV' : 'GETIV',args:[1,0]}
      code << {op:'RETURN',args:[1]}
      code.each_with_index{|instruction,index|instruction[:pc]=index;instruction[:size]=1}
      @rite.records << {id:id,nlocals:writer ? 2 : 1,nregs:3,ilen:3,symbols:['@'+name],pool:[],children:[],catch_handlers:[],instructions:code,local_names:writer ? ['value'] : []}
      @rite.records.first[:children] << id
      register_guest_method(owner,selector,id)
    end

    NATIVE_DEFINITION_METHODS={
      # BasicObject provides the private default initialize method. The
      # method-existence model is also used by `defined?(super)` queries.
      'BasicObject'=>%w[initialize __id__ equal? == ! != instance_eval instance_exec],
      # Object is the effective lower bound in snapshots that do not carry an
      # explicit BasicObject class record; include the inherited default
      # initializer in that shared method-presence catalog as well.
      'Object'=>%w[initialize inspect to_s == equal? eql? hash freeze frozen? nil? is_a? kind_of? instance_of? send __send__ public_send instance_variable_get instance_variable_set instance_variables instance_variable_defined?],
      'Kernel'=>%w[class eval caller caller_locations raise fail dup clone to_s inspect !~ === <=> hash respond_to? is_a? kind_of?],
      'Class'=>%w[new superclass inherited],
      'Module'=>%w[ruby2_keywords private_constant public_constant deprecate_constant private_class_method public_class_method],
      'Array'=>%w[[] []= size length empty? first last push << pop shift unshift clear dup clone to_a to_ary inspect to_s],
      'Hash'=>%w[[] []= size length empty? keys values default default= default_proc default_proc= to_h to_hash inspect to_s key? has_key? include? member? value? has_value? == eql?],
      'String'=>%w[[] size length bytesize empty? to_s to_str inspect + * == <=> encode!],
      'Range'=>%w[begin end exclude_end? initialize_copy],
      'Integer'=>%w[+ - * / % == <=> to_s to_i to_int],
      'Symbol'=>%w[to_s to_sym inspect],
      'Regexp'=>%w[named_captures]
    }.freeze

    def definition_alias(owner,new_name,old_name)
      found=nil
      definition_ancestors(owner).each do |ancestor|
        break if @classes[ancestor].fetch('undefined_methods',[]).include?(old_name)
        next if @classes[ancestor].fetch('removed_native_methods',[]).include?(old_name)
        if @methods.key?(ancestor+'#'+old_name) || @method_native_aliases.key?(ancestor+'#'+old_name) || native_method_defined_at?(ancestor,old_name)
          found=ancestor
          break
        end
      end
      definition_name_error("undefined method `#{old_name}' for #{owner}",old_name) unless found
      key=found+'#'+old_name
      definition_name=@method_definition_names.fetch(key,old_name)
      if @methods[key]
        body=@method_closures[key]
        register_guest_method(owner,new_name,@methods[key])
        @method_closures[owner+'#'+new_name]=body if body
        @method_definition_names[owner+'#'+new_name]=definition_name
        @method_definition_tokens[owner+'#'+new_name]=@method_definition_tokens[key] if @method_definition_tokens[key]
      else
        @methods.delete(owner+'#'+new_name)
        @method_native_aliases[owner+'#'+new_name]=(@method_native_aliases[key] || {'owner'=>found,'name'=>old_name}).dup
        @method_definition_names[owner+'#'+new_name]=definition_name
      end
      @method_visibility[owner+'#'+new_name]=@method_visibility.fetch(key,'public')
      @method_definition_tokens[owner+'#'+new_name]=@method_definition_tokens[key] if @method_definition_tokens[key]
      @method_ruby2_keywords[owner+'#'+new_name]=true if @method_ruby2_keywords[key]
      intern_symbol(new_name)
    end

    def dispatch(receiver,name,arguments,record,ins,block:nil,keywords:[])
      object=core_object(receiver)
      if !lookup_instance_method(core_class(receiver),name) && name=='catch' && keywords.empty?
        core_arity!(arguments,0..1)
        core_error('ArgumentError','block required') unless block
        tag=arguments.empty? ? allocate('Instance','class'=>'Object','ivars'=>{}) : arguments[0]
        (@initializer_catch_tags ||= []) << tag
        begin
          return dispatch(block,'call',[tag],record,ins)
        rescue GuestVM::GuestControl=>control
          raise unless control.kind=='THROW' && initializer_catch_tag_same?(tag,control.target)
          return control.value
        ensure
          @initializer_catch_tags.pop
        end
      end
      if !lookup_instance_method(core_class(receiver),name) && name=='throw' && keywords.empty?
        core_arity!(arguments,1..2)
        tag=arguments[0];value=arguments.length>1 ? arguments[1] : nil
        unless (@initializer_catch_tags || []).any?{|active|initializer_catch_tag_same?(active,tag)}
          text=tag.is_a?(Hash) && tag.key?('symbol') ? @intern_symbols.key(tag['symbol']).to_s : core_class(tag)
          error=initializer_exception('UncaughtThrowError',"uncaught throw #{text}")
          obj(error.value)['tag']=tag;obj(error.value)['value']=value
          raise error
        end
        raise GuestVM::GuestControl.new('THROW',value,tag)
      end
      # Immediate values have no object storage to duplicate. Preserve the
      # guest Ruby TypeError instead of letting the legacy fallback call
      # obj(Integer) and leak a host NoMethodError.
      if !object && %w[dup clone].include?(name)
        core_arity!(arguments,0)
        return receiver
      end
      if object && object['kind']=='Instance' && name=='=='
        selected=lookup_instance_method(core_class(receiver),'==')
        core_comparable_equal=@installed_core_methods && @installed_core_methods['Comparable#==']
        if selected && selected==core_comparable_equal
        core_arity!(arguments,1)
        if lookup_instance_method(core_class(receiver),'<=>')
          comparison=core_send(receiver,'<=>',arguments)
          return core_truth(core_send(comparison,'==',[0]))
        end
        end
      end
      if object && object['kind']=='Range' && name=='initialize_copy'
        definition_visibility!(receiver,'Range',name,record,ins)
        core_arity!(arguments,1)
        source=core_object(arguments[0])
        core_error('TypeError','wrong argument type (expected Range)') unless source && source['kind']=='Range'
        core_mutable!(object)
        %w[begin end exclude_end].each{|field|object[field]=source[field]}
        object['range_initialized']=true
        return receiver
      end
      if object && object['kind']=='Instance' && %w[+ - * / % **].include?(name) && arguments.length==1
        override=lookup_instance_method(core_class(receiver),name)
        if override && !(@installed_core_methods || {}).value?(override)
          return execute(override,receiver,arguments,block:block,keywords:keywords)
        end
      end
      if %w[__id__ object_id].include?(name)
        core_error('ArgumentError',"wrong number of arguments (given #{arguments.length}, expected 0)") unless arguments.empty?
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
      end
      if name=='__chiburu_backref_substitution_set'
        helper_entry=lookup_instance_method_entry(core_class(receiver),name)
        if helper_entry && !(@installed_core_methods || {}).value?(helper_entry[1])
          return execute_guest_method_entry(helper_entry[0],helper_entry[1],receiver,arguments,block:block,keywords:keywords,closure:helper_entry[2])
        end
        core_arity!(arguments,1)
        initializer_backref_value=arguments[0]
        core_error('TypeError','MatchData required') unless initializer_backref_value.nil? || definition_ancestors(core_class(initializer_backref_value)).include?('MatchData')
        owner=initializer_substitution_backref_owner(record,ins)
        @initializer_backrefs ||= {}
        @initializer_backrefs[owner]=initializer_backref_value
        return initializer_backref_value
      end
      if %w[__chiburu_backref_set __chiburu_backref_get].include?(name)
        frames=@initializer_frames || [];frame=frames[-2] || frames[-1]
        owner=frame && frame[:backref_owner]
        @initializer_backrefs ||= {}
        if name=='__chiburu_backref_get'
          core_arity!(arguments,0);return @initializer_backrefs[owner]
        end
        core_arity!(arguments,1);value=arguments[0]
        core_error('TypeError','MatchData required') unless value.nil? || definition_ancestors(core_class(value)).include?('MatchData')
        @initializer_backrefs[owner]=value
        return value
      end
      if name=='__method_recursive?'
        core_arity!(arguments,1..2)
        selector=method_value_selector(arguments[0],record,ins)
        active=@execution_receivers.each_with_index.count do |value,index|
          method=@methods.any?{|key,id|key.end_with?('#'+selector) && id==@execution_ids[index]}
          arg_matches=arguments.length==1 || arguments[1].nil? || (@execution_arguments && @execution_arguments[index]&.first==arguments[1])
          value==receiver && method && arg_matches
        end
        return active>1
      end
      singleton=object && (object['kind']=='ClassRef' ? @classes.dig(object['name'],'singleton_class') : object['singleton_class'])
      if !singleton && object && object['kind']=='ClassRef'
        parent=@classes[object['name']]['super']
        while parent
          ancestor=@classes.find{|_,entry|entry['id']==parent}&.first
          break unless ancestor
          singleton=@classes[ancestor]['singleton_class']
          break if singleton
          parent=@classes[ancestor]['super']
        end
      end
      lookup_owner=singleton || (object && object['kind']=='ClassRef' ? 'Class' : core_class(receiver))
      selected=nil
      definition_ancestors(lookup_owner).each do |ancestor|
        if !method_value_native_lookup?(ancestor,name) && (@methods.key?(ancestor+'#'+name) || @method_native_aliases.key?(ancestor+'#'+name))
          selected=ancestor;break
        end
        break if native_method_defined_at?(ancestor,name)
      end
      unless selected
        native_owner=nil
        definition_ancestors(lookup_owner).each do |ancestor|
          break if @classes[ancestor].fetch('undefined_methods',[]).include?(name)
          if native_method_defined_at?(ancestor,name)
            native_owner=ancestor
            break
          end
        end
        definition_visibility!(receiver,native_owner,name,record,ins) if native_owner
      end
      if !selected && native_owner == 'Regexp' && name == 'named_captures' && object && object['kind'] == 'Instance'
        core_arity!(arguments, 0)
        core_error('ArgumentError', 'no keywords accepted') unless keywords.empty?
        core_error('ArgumentError', 'unexpected block argument') if block
        values = definition_ivars(receiver)
        source = values['@source']
        options = values['@options']
        core_error('TypeError', 'Regexp source and options required') unless core_object(source)&.[]('kind') == 'String' && options.is_a?(Integer)
        begin
          captures = Regexp.new(string_core_host(source), options).named_captures
        rescue RegexpError => error
          core_error('RegexpError', error.message)
        end
        entries = captures.map do |capture_name, indexes|
          [core_string(capture_name), allocate('Array', 'elements' => indexes)]
        end
        return allocate('Hash', 'entries' => entries, 'frozen' => false)
      end
      if !selected && !object && name=='freeze'
        core_arity!(arguments,0)
        return receiver
      end
      if !selected && !object && name=='frozen?'
        core_arity!(arguments,0)
        return true
      end
      if !selected && !object && %w[dup clone].include?(name)
        core_arity!(arguments,0)
        return receiver
      end
      if object && object['kind']=='ClassRef' && name=='new' && @classes.dig(object['name'],'singleton_of')
        core_error('TypeError',"can't create instance of singleton class")
      end
      # ruby2_keywords is a private Module instance method, so it is available
      # on class/module objects through their Class/Module method lookup chain.
      # Check the resolved class-object native owner (which also observes
      # singleton undef barriers) instead of the receiver's instance ancestry.
      if object && object['kind']=='ClassRef' && name=='ruby2_keywords' && !selected && native_owner=='Module'
        core_error('ArgumentError','wrong number of arguments') if arguments.empty?
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        if ins && %w[SEND SEND0 SENDB].include?(ins[:op]) && !@definition_private_send
          core_error('NoMethodError',"private method `ruby2_keywords' called for #{definition_class_module_text(object['name'])}")
        end
        owner=object['name']
        arguments.each do |argument|
          selector=method_value_selector(argument,record,ins)
          key=owner+'#'+selector
          if !definition_ancestors(owner).any?{|candidate|@methods.key?(candidate+'#'+selector) || @method_native_aliases.key?(candidate+'#'+selector) || native_method_defined_at?(candidate,selector)}
            core_error('NameError',"undefined method `#{selector}' for class '#{definition_class_module_text(owner)}'")
          end
          unless @methods.key?(key)
            warn("Skipping set of ruby2_keywords flag for #{selector} (can only set in method defining module)")
            next
          end
          id=@methods.fetch(key)
          enter=@rite.records.fetch(id)[:instructions].first
          spec=enter && enter[:op]=='ENTER' ? ClosureValues::PositionalEntry.decode(enter[:args].first) : nil
          eligible=spec && spec[:rest].positive? && spec.values_at(:required,:optional,:post,:keywords,:keyword_rest).all?(&:zero?)
          unless eligible
            warn("Skipping set of ruby2_keywords flag for #{selector} (method accepts keywords or post arguments or method does not accept argument splat)")
            next
          end
          @method_ruby2_keywords[key]=true
          token=@method_definition_tokens[key]
          @method_definition_tokens.each{|candidate,candidate_token|@method_ruby2_keywords[candidate]=true if candidate_token==token} if token
        end
        return nil
      end
      # Builtin class-level operations take precedence over an inherited
      # Class instance-method alias with the same selector. A user-defined
      # method in the class object's singleton ancestry still wins.
      if object && object['kind']=='ClassRef' && name=='[]' &&
          definition_native_ancestor?(object['name'],'Array') && (!selected || selected=='Class')
        core_error('ArgumentError','native operation does not accept explicit keywords') unless keywords.empty?
        @object_graph_used=true
        return allocate('Array','elements'=>arguments.dup,'class'=>object['name'],'ivars'=>{})
      end
      if selected && (method=@methods[selected+'#'+name])
        method_block=@method_closures[selected+'#'+name]
        definition_visibility!(receiver,selected,name,record,ins)
        # Route selected bundled String compatibility methods through
        # GuestStringCore's native semantics. GuestCoreDefinitions is prepended
        # above it, so executing these captured shim IREPs here bypasses the
        # shim identity check and can depend on helpers absent from old saves.
        if object && object['kind']=='String' && %w[dump upcase upcase! downcase downcase! capitalize capitalize! swapcase swapcase! encode encode!].include?(name) &&
            (@installed_core_methods || {}).value?(method)
          return super(receiver,name,arguments,record,ins,block:block,keywords:keywords)
        end
        return execute_guest_method_entry(selected+'#'+name,method,receiver,arguments,block:block,keywords:keywords,closure:method_block)
      end
      if !selected && object && object['kind']=='ClassRef' && object['name']=='Fiber' && name=='current'
        core_arity!(arguments,0)
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        core_error('ArgumentError','unexpected block argument') if block
        @guest_fiber_current ||= allocate('Instance','class'=>'Fiber','ivars'=>{},'guest_fiber_current'=>true)
        return @guest_fiber_current
      end
      if !selected && ((object && object['kind']=='ClassRef' && object['name']=='Fiber' && %w[new yield].include?(name)) ||
          (object && object['kind']=='Instance' && object['class']=='Fiber' && %w[resume transfer].include?(name)))
        core_error('NotImplementedError',"Fiber##{name} is not implemented")
      end
      if object && object['kind']=='ClassRef' && %w[to_s inspect].include?(name) &&
          !(selected && @classes.dig(selected,'singleton_of'))
        core_arity!(arguments,0)
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        return core_string(definition_class_module_text(object['name']))
      end
      if !selected && name=='__ENCODING__' && object && object['main']
        core_arity!(arguments,0)
        return core_string('UTF-8')
      end
      if !selected && object && object['main'] && %w[to_s inspect].include?(name)
        core_arity!(arguments,0)
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        return core_string('main')
      end
      if !selected && receiver.is_a?(Hash) && receiver.key?('symbol') && %w[to_s id2name].include?(name)
        core_arity!(arguments,0);return core_string(@intern_symbols.key(receiver['symbol']))
      end
      if !selected && receiver.is_a?(Hash) && receiver.key?('symbol') && name=='to_proc'
        core_arity!(arguments,0)
        return allocate('NativeProc','receiver'=>receiver,'method'=>'symbol_send','arity'=>nil)
      end
      if !selected && receiver.is_a?(Hash) && receiver.key?('symbol') && %w[to_sym intern].include?(name)
        core_arity!(arguments,0);return receiver
      end
      if !selected && object && object['kind']=='Enumerator'
        return object['receiver'] if name=='__enum_target'
        return intern_symbol(object['method'] || 'each') if name=='__enum_method'
        return allocate('Array','elements'=>(object['arguments'] || []).dup) if name=='__enum_arguments'
        if name=='__enum_each'
          core_error('ArgumentError','no keywords accepted') unless keywords.empty?
          return receiver if !block && arguments.empty?
          combined=(object['arguments'] || [])+arguments
          return array_ext_enum(object['receiver'],object['method'],combined) unless block
          return core_send(object['receiver'],object['method'],combined,block:block)
        end
        if name=='__enum_rewind'
          core_arity!(arguments,0);core_error('ArgumentError','no keywords accepted') unless keywords.empty?
          @core_enum_fibers&.delete(object['id']);@core_enum_frames&.delete(object['id']);@core_enum_contexts&.delete(object['id'])
          %w[peek peek_values sequence feed enum_started stop_result].each{|field|object.delete(field)}
          object['cursor']=0
          return receiver
        end
        if name=='__enum_feed'
          core_arity!(arguments,1);core_error('ArgumentError','no keywords accepted') unless keywords.empty?
          core_error('TypeError','feed value already set') if object.key?('feed')
          object['feed']=arguments[0]
          return nil
        end
      end
      if !selected && name=='__enum_stop_result' && object && object['kind']=='GuestException'
        core_arity!(arguments,0);return object['result']
      end
      if !selected && object && object['main'] && name=='include' && keywords.empty?
        core_error('ArgumentError','wrong number of arguments') if arguments.empty?
        target='Object'
        entry=@classes.fetch(target)
        core_mutable!(entry)
        arguments.reverse_each do |argument|
          included=core_object(argument)
          core_error('TypeError','wrong argument type (expected Module)') unless included && included['kind']=='ClassRef' && @classes.dig(included['name'],'module')
          module_name=included['name']
          core_error('ArgumentError','cyclic include detected') if definition_ancestors(module_name).include?(target)
          (entry['includes'] ||= []).unshift(module_name) unless definition_ancestors(target).include?(module_name)
          hook_owner=@classes.dig(module_name,'singleton_class')
          hook=hook_owner && lookup_instance_method(hook_owner,'included')
          definition_invoke_hook(hook_owner,'included',argument,[class_value(target)]) if hook
        end
        return receiver
      end
      if name=='extend' && object && keywords.empty?
        core_error('ArgumentError','wrong number of arguments (given 0, expected 1+)') if arguments.empty?
        target=definition_singleton(receiver)
        entry=@classes.fetch(target)
        core_mutable!(entry)
        arguments.reverse_each do |argument|
          included=core_object(argument)
          core_error('TypeError','wrong argument type (expected Module)') unless included && included['kind']=='ClassRef' && @classes.dig(included['name'],'module')
          module_name=included['name']
          core_error('ArgumentError','cyclic include detected') if definition_ancestors(module_name).include?(target)
          (entry['includes'] ||= []).unshift(module_name) unless definition_ancestors(target).include?(module_name)
          hook_owner=@classes.dig(module_name,'singleton_class')
          hook=hook_owner && lookup_instance_method(hook_owner,'extended')
          definition_invoke_hook(hook_owner,'extended',argument,[receiver]) if hook
        end
        return receiver
      end
      if name=='extend' && !object
        core_error('TypeError',"can't define singleton")
      end
      if !selected && %w[block_given? iterator?].include?(name)
        core_arity!(arguments,0)
        return definition_block_given?
      end
      if !selected && name=='__string_intern' && object && object['kind']=='String'
        core_arity!(arguments,0)
        return intern_symbol([object['bytes']].pack('H*').force_encoding(Encoding::UTF_8))
      end
      if !selected && object && object['kind']=='ClassRef' && object['name']=='Time' && %w[__clock_millis __local_epoch __local_offset __local_dst].include?(name)
        if name=='__clock_millis'
          core_arity!(arguments,0);result=Time.now.to_f*1000
        elsif name=='__local_epoch'
          core_arity!(arguments,6)
          values=arguments.map{|value|core_object(value)&.[]('kind')=='Float' ? [obj(value)['bits']].pack('Q<').unpack1('d') : value}
          result=Time.local(*values).to_f
        else
          core_arity!(arguments,1)
          seconds=core_object(arguments[0])&.[]('kind')=='Float' ? [obj(arguments[0])['bits']].pack('Q<').unpack1('d') : arguments[0]
          time=Time.at(seconds)
          return name=='__local_offset' ? time.utc_offset : (time.dst? ? 1 : 0)
        end
        return allocate('Float','bits'=>[result].pack('d').unpack1('Q<'))
      end
      if !selected && %w[__vm_base64_encode __vm_base64_encode_lines __vm_base64_decode_text __vm_base64_decode_end].include?(name)
        core_arity!(arguments,name=='__vm_base64_encode' ? 0 : 1)
        core_error('TypeError','String receiver required') unless object && object['kind']=='String'
        text=[object['bytes']].pack('H*')
        return core_string([text].pack('m0')) if name=='__vm_base64_encode'
        if name=='__vm_base64_encode_lines'
          line=arguments[0]
          core_error('TypeError','Integer line required') unless line.is_a?(Integer)
          core_error('ArgumentError','invalid line width') unless line>0 && line<=1048520
          out=''.b;at=0
          while at<text.bytesize
            out<<[text.byteslice(at,line)].pack('m0')<<"\n";at+=line
          end
          return core_string(out)
        end
        offset=arguments[0]
        core_error('TypeError','Integer offset required') unless offset.is_a?(Integer)
        core_error('ArgumentError','invalid offset') unless offset>=0 && offset<=text.bytesize
        # Same permissive byte/padding policy as the Ruby reference helper.
        start=offset
        offset+=1 while offset<text.bytesize && text.getbyte(offset)!=61
        if offset<text.bytesize
          offset+=1
          offset+=1 while offset<text.bytesize && [61,10,13].include?(text.getbyte(offset))
        end
        value=text.byteslice(start,offset-start).unpack1('m')
        return offset if name=='__vm_base64_decode_end'
        result=core_string(value)
        obj(result)['string_mode']='binary' if value.bytes.any?{|byte|byte>=128}
        return result
      end
      if !selected && name=='__vm_pack_integer'
        core_arity!(arguments,2)
        width,big=arguments
        core_error('TypeError','Integer receiver and width required') unless receiver.is_a?(Integer) && width.is_a?(Integer)
        core_error('ArgumentError','invalid integer width') unless [1,2,4,8].include?(width)
        bytes=Array.new(width){|i|(receiver>>(8*(core_truth(big) ? width-1-i : i)))&255}
        return core_string(bytes.pack('C*'))
      end
      if !selected && name=='__vm_unpack_integer'
        core_arity!(arguments,4)
        offset,width,big,signed=arguments
        core_error('TypeError','String receiver and Integer offset/width required') unless object && object['kind']=='String' && offset.is_a?(Integer) && width.is_a?(Integer)
        text=[object['bytes']].pack('H*')
        core_error('ArgumentError','invalid integer slice') unless [1,2,4,8].include?(width) && offset>=0 && offset+width<=text.bytesize
        value=0
        width.times{|i|value|=text.getbyte(offset+i)<<(8*(core_truth(big) ? width-1-i : i))}
        value-=1<<(width*8) if core_truth(signed) && value>=(1<<(width*8-1))
        # The runtime stores signed int61; the public Ruby wrapper checks Q/q range.
        return ((value+(1<<60))%(1<<61))-(1<<60)
      end
      if !selected && name=='__vm_pack_float'
        core_arity!(arguments,2)
        number=object && object['kind']=='Float' ? [object['bits']].pack('Q<').unpack1('d') : receiver
        core_error('TypeError','numeric receiver required') unless number.is_a?(Numeric)
        width,big=arguments;core_error('ArgumentError','invalid float width') unless [4,8].include?(width)
        return core_string([number].pack(width==4 ? (core_truth(big) ? 'g' : 'e') : (core_truth(big) ? 'G' : 'E')))
      end
      if !selected && name=='__vm_unpack_float'
        core_arity!(arguments,2)
        core_error('TypeError','String receiver required') unless object && object['kind']=='String'
        width,big=arguments;core_error('ArgumentError','invalid float width') unless [4,8].include?(width)
        number=[object['bytes']].pack('H*').unpack1(width==4 ? (core_truth(big) ? 'g' : 'e') : (core_truth(big) ? 'G' : 'E'))
        return nil unless number
        return allocate('Float','bits'=>[number].pack('d').unpack1('Q<'))
      end
      if !selected && %w[raise fail].include?(name)
        return definition_raise(arguments)
      end
      if !selected && %w[send __send__ public_send].include?(name)
        core_error('ArgumentError','no method name given') if arguments.empty?
        core_arity!(arguments,1..)
        selector=method_value_selector(arguments.first,record,ins)
        previous_private=@definition_private_send
        @definition_private_send=name!='public_send'
        begin
          return dispatch(receiver,selector,arguments.drop(1),record,ins,block:block,keywords:keywords)
        ensure
          @definition_private_send=previous_private
        end
      end
      if !selected && name=='nil?'
        core_arity!(arguments,0);return receiver.nil?
      end
      if !selected && name=='__update_hash'
        core_arity!(arguments,3)
        old_hash,index,item_hash=arguments
        core_error('TypeError','Integer required') unless [old_hash,index,item_hash].all?{|v|v.is_a?(Integer)}
        return old_hash ^ (((item_hash & 0xffff_ffff) << (index % 16)))
      end
      if !selected && object && object['kind']=='Range' && %w[begin end exclude_end?].include?(name)
        core_arity!(arguments,0);return object[name=='exclude_end?' ? 'exclude_end' : name]
      end
      if !selected && name=='__case_eqq'
        core_arity!(arguments,1)
        return false if receiver.nil?
        values=object && object['kind']=='Array' ? receiver : lookup_instance_method(core_class(receiver),'to_a') && core_send(receiver,'to_a')
        return core_truth(core_send(receiver,'===',arguments)) unless values
        array=core_object(values);core_error('TypeError','to_a must return Array') unless array && array['kind']=='Array'
        return array['elements'].any?{|value|core_truth(core_send(value,'===',arguments))}
      end
      if !selected && object && object['kind']=='Closure' && name=='==='
        return execute(object.fetch('irep'),object.fetch('self'),arguments,closure:receiver,block:block,keywords:keywords)
      end
      if !selected && name=='==='
        core_arity!(arguments,1)
        return core_send(arguments[0],'is_a?',[receiver]) if object && object['kind']=='ClassRef'
        return core_send(receiver,'include?',arguments) if object && object['kind']=='Range'
        return core_equal(receiver,arguments[0])
      end
      if !selected && name=='!='
        core_arity!(arguments,1);return !core_truth(dispatch(receiver,'==',arguments,record,ins))
      end
      if !selected && name=='!'
        core_arity!(arguments,0);return !core_truth(receiver)
      end
      if !selected && %w[is_a? kind_of?].include?(name)
        core_arity!(arguments,1)
        klass=core_object(arguments[0]);core_error('TypeError','class or module required') unless klass && klass['kind']=='ClassRef'
        runtime_class=object && object['kind']=='ClassRef' ? core_class(receiver) : lookup_owner
        return definition_ancestors(runtime_class).include?(klass['name'])
      end
      if !selected && name=='instance_of?'
        core_arity!(arguments,1)
        klass=core_object(arguments[0]);core_error('TypeError','class or module required') unless klass && klass['kind']=='ClassRef'
        return core_class(receiver)==klass['name']
      end
      if !selected && name=='respond_to?'
        core_arity!(arguments,1..2)
        begin
          selector=method_value_selector(arguments[0],record,ins)
        rescue Unsupported
          core_error('TypeError','method name must be Symbol or String')
        end
        include_private=arguments.length>1 && core_truth(arguments[1])
        found_owner=nil
        definition_ancestors(lookup_owner).each do |ancestor|
          break if @classes[ancestor].fetch('undefined_methods',[]).include?(selector)
          if @methods.key?(ancestor+'#'+selector) || @method_native_aliases.key?(ancestor+'#'+selector) || native_method_defined_at?(ancestor,selector)
            found_owner=ancestor
            break
          end
        end
        if found_owner
          visibility=definition_method_visibility_on_owner(lookup_owner,selector)
          return true if include_private || visibility=='public'
        end
        # Ruby's reflection protocol lets objects advertise dynamically handled
        # messages. Keep the hook on ordinary dispatch so overrides and errors
        # remain observable to callers.
        hook=lookup_instance_method(lookup_owner,'respond_to_missing?')
        return core_truth(definition_invoke_hook(lookup_owner,'respond_to_missing?',receiver,[arguments[0],include_private])) if hook
        return false
      end
      if !selected && %w[object_id __id__].include?(name)
        core_arity!(arguments,0)
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        return object ? object['id']*2 : receiver.is_a?(Integer) ? receiver*2+1 : receiver.nil? ? 4 : receiver==true ? 20 : receiver==false ? 0 : receiver['symbol']*256+14
      end
      if !selected && %w[dup clone].include?(name) && object && object['kind']=='Mutex'
        core_arity!(arguments,0)
        owner=object['class'] || 'Mutex'
        copy=allocate('Mutex',object.reject{|key,_|%w[id kind singleton_class frozen locked].include?(key)}.merge('class'=>owner,'locked'=>false,'ivars'=>object.fetch('ivars',{}).dup,'frozen'=>false))
        definition_copy_singleton(receiver,copy) if name=='clone'
        hook_name=name=='clone' ? 'initialize_clone' : 'initialize_dup'
        hook_name='initialize_copy' unless lookup_instance_method(owner,hook_name)
        definition_invoke_hook(owner,hook_name,copy,[receiver])
        obj(copy)['frozen']=true if name=='clone' && object['frozen']
        return copy
      end
      if !selected && %w[dup clone].include?(name) && object && object['kind']=='Range'
        core_arity!(arguments,0)
        owner=object['class'] || 'Range'
        copy=allocate('Range',object.reject{|key,_|%w[id kind singleton_class frozen].include?(key)}.merge('class'=>owner,'ivars'=>object.fetch('ivars',{}).dup,'frozen'=>false))
        definition_copy_singleton(receiver,copy) if name=='clone'
        hook_name=name=='clone' ? 'initialize_clone' : 'initialize_dup'
        hook_name='initialize_copy' unless lookup_instance_method(owner,hook_name)
        definition_invoke_hook(owner,hook_name,copy,[receiver])
        obj(copy)['frozen']=true if name=='clone' && object['frozen']
        return copy
      end
      if !selected && %w[dup clone].include?(name) && object && object['kind']=='Enumerator'
        core_arity!(arguments,0);core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        active=object.key?('enum_started') || object.key?('sequence') || object.key?('peek') || object.key?('peek_values') || object.key?('feed') || object.fetch('cursor',0)>0 || (@core_enum_fibers && @core_enum_fibers.key?(object['id']))
        core_error('TypeError','can\'t copy execution context') if active
        fields=object.reject{|key,_|%w[id kind singleton_class frozen].include?(key)}
        fields['arguments']=(object['arguments'] || []).dup
        fields['cursor']=0
        copy=allocate('Enumerator',fields.merge('frozen'=>false))
        definition_copy_singleton(receiver,copy) if name=='clone'
        obj(copy)['frozen']=true if name=='clone' && object['frozen']
        return copy
      end
      if !selected && %w[dup clone].include?(name) && object && object['kind']=='Instance'
        core_arity!(arguments,0)
        copy=allocate('Instance',object.reject{|key,_|%w[id kind singleton_class].include?(key)}.merge('ivars'=>object.fetch('ivars',{}).dup,'frozen'=>false))
        owner=object['class']
        hook_name=name=='clone' ? 'initialize_clone' : 'initialize_dup'
        hook_name='initialize_copy' unless lookup_instance_method(owner,hook_name)
        definition_invoke_hook(owner,hook_name,copy,[receiver])
        definition_copy_singleton(receiver,copy) if name=='clone'
        obj(copy)['frozen']=true if name=='clone' && object['frozen']
        return copy
      end
      if !selected && %w[instance_variable_get instance_variable_set instance_variable_defined? remove_instance_variable instance_variables].include?(name)
        core_arity!(arguments,name=='instance_variables' ? 0 : name=='instance_variable_set' ? 2 : 1)
        values=object ? definition_ivars(receiver) : {}
        return allocate('Array','elements'=>values.keys.map{|key|intern_symbol(key)}) if name=='instance_variables'
        key=definition_ivar_name(arguments[0],record,ins)
        return values[key] if name=='instance_variable_get'
        return values.key?(key) if name=='instance_variable_defined?'
        if name=='remove_instance_variable'
          core_mutable!(object) if object
          core_error('NameError',"instance variable #{key} not defined") unless values.key?(key)
          return values.delete(key)
        end
        core_error('ArgumentError','cannot set instance variables') unless object
        core_mutable!(object['kind']=='ClassRef' ? @classes.fetch(object['name']) : object)
        return values[key]=arguments[1]
      end
      if object && object['kind']=='GuestException' && !selected
        case name
        when 'message','to_s' then core_arity!(arguments,0);return object['message']
        when 'inspect'
          core_arity!(arguments,0)
          message=object['message']
          text=[obj(message).fetch('bytes')].pack('H*')
          # Ruby displays an exception's class name alone when its message is
          # the default (or an explicitly empty string).
          return core_string(object['class']) if text.empty?
          core_string("#<#{object['class']}: #{text}>")
        when 'name','args','receiver','cause','backtrace' then core_arity!(arguments,0);return object[name]
        when 'set_backtrace' then core_arity!(arguments,1);return object['backtrace']=arguments[0]
        when 'initialize'
          max=object['class']=='NoMethodError' ? 3 : %w[NameError].include?(object['class']) ? 2 : 1
          core_arity!(arguments,0..max)
          core_mutable!(object)
          supplied=!arguments.empty? && !arguments[0].nil?
          message=supplied ? arguments[0] : core_string(object['class'])
          message=core_send(message,'to_s') unless core_object(message)&.[]('kind')=='String'
          object['message']=message
          object['explicit_message']=supplied
          if %w[NameError NoMethodError].include?(object['class'])
            object['name']=arguments.length>1 ? arguments[1] : nil
          end
          if object['class']=='NoMethodError'
            object['args']=arguments.length>2 ? arguments[2] : nil
            object['receiver']=nil
          end
          return receiver
        when 'exception'
          core_arity!(arguments,0..1)
          return receiver if arguments.empty? || arguments[0]==receiver
          replacement=arguments[0]
          copy=definition_exception(object['class'],replacement,explicit:!replacement.nil?)
          cloned=core_object(copy)
          %w[name args receiver cause backtrace].each{|field|cloned[field]=object[field]}
          return copy
        end
      end
      if !selected && object && object['kind']=='ClassRef' && object['name']=='Host' && name=='read' && arguments.length==2
        resource=core_object(arguments[0]);payload=core_object(arguments[1])
        if resource && resource['kind']=='String' && payload && payload['kind']=='Array'
          url=[resource['bytes']].pack('H*')
          if url=='regexp://metadata'
            core_arity!(payload['elements'],2)
            source=core_object(payload['elements'][0]);flags=payload['elements'][1]
            core_error('TypeError','Regexp host source and integer options required') unless source && source['kind']=='String' && flags.is_a?(Integer)
            pattern=string_core_host(payload['elements'][0])
            begin
              compiled=Regexp.new(pattern,flags)
            rescue RegexpError => error
              core_error('RegexpError',error.message)
            end
            mode=case compiled.encoding
            when Encoding::UTF_8 then 'UTF_8'
            when Encoding::US_ASCII then 'US_ASCII'
            when Encoding::ASCII_8BIT then 'BINARY'
            else core_error('Unsupported','Regexp encoding is outside the supported guest set')
            end
            names=compiled.names.map{|entry|core_string(entry)}
            named=compiled.named_captures.to_h{|name,indices|[name,indices]}
            return allocate('Array','elements'=>[compiled.options,core_string(mode),compiled.fixed_encoding? ? 6 : 2,allocate('Array','elements'=>names),named])
          end
          if %w[regexp://match regexp://match/data].include?(url)
            values=payload['elements'];core_arity!(values,4)
            source=core_object(values[0]);input=core_object(values[2])
            core_error('TypeError','Regexp host strings required') unless source && source['kind']=='String' && input && input['kind']=='String'
            pattern=string_core_host(values[0])
            text=string_core_host(values[2])
            flags=values[1];at=values[3]
            core_error('TypeError','Regexp host integer parameters required') unless flags.is_a?(Integer) && at.is_a?(Integer)
            if url=='regexp://match/data'
              return nil if at<0 || at>text.bytesize
              prefix=text.byteslice(0,at)
              core_error('ArgumentError','offset inside UTF-8 character') unless prefix.valid_encoding?
              at=prefix.length
            end
            begin
              found=Regexp.new(pattern,flags).match(text,at)
            rescue RegexpError => error
              core_error('RegexpError',error.message)
            end
            return !found.nil? if url=='regexp://match'
            return nil unless found
            spans=(0...found.length).map do |i|
              found.begin(i) ? allocate('Array','elements'=>[text[0,found.begin(i)].bytesize,text[0,found.end(i)].bytesize]) : nil
            end
            return allocate('Array','elements'=>spans)
          end
        end
      end
      if object && object['kind']=='ClassRef'
        owner=object['name']
        if %w[private_class_method public_class_method].include?(name) && keywords.empty?
          core_arity!(arguments,0..)
          return receiver if arguments.empty?
          core_mutable!(@classes.fetch(owner))
          singleton_owner=@classes.dig(owner,'singleton_class') || definition_singleton(receiver)
          entry=@classes.fetch(singleton_owner)
          core_mutable!(entry)
          visibility=name=='private_class_method' ? 'private' : 'public'
          arguments.each do |argument|
            selector=method_value_selector(argument,record,ins)
            found=nil
            definition_ancestors(singleton_owner).each do |candidate|
              break if @classes[candidate].fetch('undefined_methods',[]).include?(selector)
              if @methods.key?(candidate+'#'+selector) || @method_native_aliases.key?(candidate+'#'+selector) || native_method_defined_at?(candidate,selector)
                found=candidate
                break
              end
            end
            core_error('NameError',"undefined method `#{selector}' for class '#{definition_class_module_text(owner)}'") unless found
            @method_visibility[singleton_owner+'#'+selector]=visibility
          end
          @visibility_profile=true
          return receiver
        end
        if name=='const_get' && keywords.empty?
          core_arity!(arguments,1..2)
          inherit=arguments.length<2 || core_truth(arguments[1])
          raw=arguments[0]
          raw_object=core_object(raw)
          if raw_object && raw_object['kind']=='String'
            text=[raw_object['bytes']].pack('H*')
            return definition_constant_path(receiver,text,inherit)
          end
          selector=definition_constant_selector(raw,record,ins)
          found,value=definition_constant_lookup(owner,selector,inherit)
          return value if found
          return definition_const_missing(receiver,owner,selector)
        end
        if name=='const_set' && keywords.empty?
          core_arity!(arguments,2)
          selector=definition_constant_selector(arguments[0],record,ins)
          core_mutable!(@classes.fetch(owner))
          return definition_constant_set(owner,selector,arguments[1]) && arguments[1]
        end
        if name == 'deprecate_constant' && keywords.empty?
          core_mutable!(@classes.fetch(owner))
          return receiver if arguments.empty?
          deprecated = (@classes[owner]['deprecated_constants'] ||= [])
          arguments.each do |argument|
            selector = definition_constant_selector(argument, record, ins)
            core_error('NameError', "constant #{definition_class_module_text(owner)}::#{selector} not defined") unless definition_constant_declared?(owner, selector)
            deprecated << selector unless deprecated.include?(selector)
          end
          return receiver
        end
        if %w[private_constant public_constant].include?(name) && keywords.empty?
          core_arity!(arguments,1..)
          core_mutable!(@classes.fetch(owner))
          constants=@classes.fetch(owner).fetch('constants',{})
          private_names=(@classes[owner]['private_constants'] ||= [])
          arguments.each do |argument|
            selector=definition_constant_selector(argument,record,ins)
            core_error('NameError',"constant #{definition_class_module_text(owner)}::#{selector} not defined") unless constants.key?(selector)
            if name=='private_constant'
              private_names << selector unless private_names.include?(selector)
            else
              private_names.delete(selector)
            end
          end
          return receiver
        end
        if name=='const_defined?' && keywords.empty?
          core_arity!(arguments,1..2)
          inherit=arguments.length<2 || core_truth(arguments[1])
          raw_object=core_object(arguments[0])
          if raw_object && raw_object['kind']=='String'
            text=[raw_object['bytes']].pack('H*')
            absolute=text.start_with?('::');parts=text.sub(/\A::/,'').split('::', -1)
            core_error('NameError',"wrong constant name #{text}") if parts.empty? || parts.any?{|part|!/\A[A-Z]\w*\z/u.match?(part)}
            current=absolute ? 'Object' : owner
            parts.each_with_index do |part,index|
              return definition_constant_present?(current, part, inherit) if index == parts.length - 1
              found, value = definition_constant_lookup(current, part, inherit)
              return false unless found
              next_object = core_object(value)
              core_error('TypeError', "#{part} is not a class/module") unless next_object && next_object['kind'] == 'ClassRef'
              current = next_object['name']
            end
          end
          selector=definition_constant_selector(arguments[0],record,ins)
          return definition_constant_present?(owner, selector, inherit)
        end
        if name=='constants' && keywords.empty?
          core_arity!(arguments,0..1)
          inherit=arguments.empty? || core_truth(arguments[0])
          chain=inherit ? definition_ancestors(owner) : [owner]
          chain=chain.reject{|candidate|candidate=='Object'} unless owner=='Object'
          selectors=chain.flat_map{|candidate|@classes[candidate].fetch('constants',{}).keys-@classes[candidate].fetch('private_constants',[])}.uniq
          return allocate('Array','elements'=>selectors.map{|selector|intern_symbol(selector)})
        end
        if name=='remove_const' && keywords.empty?
          core_arity!(arguments,1)
          selector=method_value_selector(arguments[0],record,ins)
          core_error('NameError',"'#{selector}' is not allowed as a constant variable name") unless /\A[A-Z]\w*\z/u.match?(selector)
          core_mutable!(@classes.fetch(owner))
          constants=@classes[owner].fetch('constants',{})
          core_error('NameError',"constant #{definition_class_module_text(owner)}::#{selector} not defined") unless constants.key?(selector)
          value=constants.delete(selector)
          @classes[owner].fetch('private_constants',[]).delete(selector)
          @classes[owner].fetch('deprecated_constants',[]).delete(selector)
          removed=core_object(value)
          if removed && removed['kind']=='ClassRef' && @classes[removed['name']]
            @classes[removed['name']]['removed_constant']=true
          end
          return value
        end
        if name=='ancestors'
          core_arity!(arguments,0)
          return allocate('Array','elements'=>definition_ancestors(owner).map{|ancestor|class_value(ancestor)})
        end
        if name=='include?'
          core_arity!(arguments,1)
          candidate=core_object(arguments[0])
          core_error('TypeError','argument must be a module') unless candidate && candidate['kind']=='ClassRef' && @classes.dig(candidate['name'],'module')
          return candidate['name']!=owner && definition_ancestors(owner).include?(candidate['name'])
        end
        if %w[method_defined? public_method_defined? protected_method_defined? private_method_defined?].include?(name)
          core_arity!(arguments,1)
          selector=method_value_selector(arguments[0],record,ins)
          found=definition_ancestors(owner).find{|ancestor|@methods.key?(ancestor+'#'+selector) || @method_native_aliases.key?(ancestor+'#'+selector) || native_method_defined_at?(ancestor,selector)}
          visibility=found && definition_method_visibility_on_owner(owner,selector)
          return false unless found
          return visibility=='private' if name=='private_method_defined?'
          return visibility=='protected' if name=='protected_method_defined?'
          return visibility=='public' if name=='public_method_defined?'
          return visibility!='private'
        end
        if %w[dup clone].include?(name) && arguments.empty? && keywords.empty? && !block
          original=@classes.fetch(owner)
          generated="AnonymousClassCopy#{@classes.length}"
          copy=Marshal.load(Marshal.dump(original));copy.delete('reopened')
          copy.delete('frozen') if name=='dup'
          copy['anonymous']=true
          copied_native=NATIVE_DEFINITION_METHODS.fetch(owner,[])
          copy['native_methods']=copied_native.dup unless copied_native.empty?
          native_base=original['native_base'] || (original['builtin'] && %w[Array Range String Hash].include?(owner) ? owner : nil)
          copy['native_base']=native_base if native_base
          copy.delete('singleton_class')
          copy['id']=(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1
          @classes[generated]=copy
          prefix=owner+'#';target_prefix=generated+'#'
          @methods.to_a.each{|key,value|@methods[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
          @method_native_aliases.to_a.each{|key,value|@method_native_aliases[target_prefix+key.delete_prefix(prefix)]=Marshal.load(Marshal.dump(value)) if key.start_with?(prefix)}
          @method_visibility.to_a.each{|key,value|@method_visibility[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
          @method_closures.to_a.each{|key,value|@method_closures[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
          @method_definition_names.to_a.each{|key,value|@method_definition_names[target_prefix+key.delete_prefix(prefix)]=key.delete_prefix(prefix) if key.start_with?(prefix)}
          @method_definition_tokens.to_a.each{|key,value|@method_definition_tokens[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
          @method_ruby2_keywords.to_a.each{|key,value|@method_ruby2_keywords[target_prefix+key.delete_prefix(prefix)]=value if key.start_with?(prefix)}
          definition_copy_class_singleton(owner,generated,preserve_frozen:name=='clone')
          target=class_value(generated)
          @classes[generated]['frozen']=true if name=='clone' && original['frozen']
          return target
        end
        if %w[new exception].include?(name) && definition_exception_class?(owner)
          instance=definition_exception(owner)
          hook_entry=lookup_instance_method_entry(owner,'initialize')
          if hook_entry
            _hook_key,hook,hook_closure=hook_entry
            execute_guest_method_entry(_hook_key,hook,instance,arguments,closure:hook_closure,block:block,keywords:keywords)
          else
            dispatch(instance,'initialize',arguments,record,ins,block:block,keywords:keywords)
          end
          return instance
        end
        if owner=='Module' && name=='nesting' && arguments.empty?
          return allocate('Array','elements'=>@record_nesting.fetch(@execution_ids.last,[]).map{|entry|class_value(entry)})
        end
        if name=='undef_method'
          arguments.each{|arg|definition_undef(owner,method_value_selector(arg,record,ins))}
          return receiver
        end
        if name=='module_function'
          core_error('TypeError','module required') unless @classes[owner]['module']
          if arguments.empty?
            frame=@visibility_frames.last
            unsupported(record,ins,'default module_function needs a lexical module activation') unless frame && frame['owner']==owner
            frame['default']='private'
            frame['module_function']=true
            @visibility_profile=true
            return receiver
          end
          arguments.each do |arg|
            selector=method_value_selector(arg,record,ins);id=lookup_instance_method(owner,selector)
            core_error('NameError','undefined method') unless id
            target=definition_singleton(receiver);register_guest_method(target,selector,id)
            @method_definition_tokens[target+'#'+selector]=@method_definition_tokens[owner+'#'+selector] if @method_definition_tokens[owner+'#'+selector]
            @method_ruby2_keywords[target+'#'+selector]=true if @method_ruby2_keywords[owner+'#'+selector]
            @method_visibility[owner+'#'+selector]='private'
          end
          return receiver
        end
        if name=='inherited'
          core_arity!(arguments,1);return nil
        end
        if name=='allocate'
          core_arity!(arguments,0)
          core_error('TypeError','cannot create an instance of Module') if @classes[owner]['module']
          if definition_ancestors(owner).include?('Array')
            @object_graph_used=true
            return allocate('Array','elements'=>[],'class'=>owner,'ivars'=>{})
          end
          return allocate('Instance','class'=>owner,'ivars'=>{})
        end
        if name=='superclass' && arguments.empty?
          parent=@classes.find{|_,entry|entry['id']==@classes[owner]['super']}&.first
          return parent && class_value(parent)
        end
        if name=='ancestors' && arguments.empty?
          return allocate('Array','elements'=>definition_ancestors(owner).map{|ancestor|class_value(ancestor)})
        end
        if name=='name' && arguments.empty?
          display=definition_display_name(owner)
          return display ? core_string(display) : nil
        end
        if name=='define_method' && keywords.empty? && block
          core_arity!(arguments,1)
          selector=method_value_selector(arguments.first,record,ins)
          code=obj(block)
          body=allocate('Closure',code.reject{|key,_|%w[id kind].include?(key)}.merge('strict'=>true,'orphan'=>false,'method_definition'=>true))
          register_guest_method(owner,selector,code.fetch('irep'))
          @method_closures[owner+'#'+selector]=body
          @method_ruby2_keywords[owner+'#'+selector]=true if @irep_ruby2_keywords[code.fetch('irep')]
          return intern_symbol(selector)
        end
        if name=='new' && %w[Class Module].include?(owner)
          core_arity!(arguments,owner=='Class' ? 0..1 : 0)
          superclass=arguments.empty? ? 'Object' : core_object(arguments[0])&.[]('name')
          core_error('TypeError','superclass must be a Class') if owner=='Class' && (!superclass || @classes.dig(superclass,'module'))
          generated="Anonymous#{owner}#{@classes.length}"
          @classes[generated]={'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>owner=='Module' ? nil : @classes.fetch(superclass)['id'],'anonymous'=>true}
          @classes[generated]['module']=true if owner=='Module'
          target=class_value(generated)
          if owner=='Class' && superclass
            hook_owner=definition_singleton(class_value(superclass))
            if (hook=lookup_instance_method_entry(hook_owner,'inherited'))
              key,id,closure=hook
              execute_guest_method_entry(key,id,class_value(superclass),[target],closure:closure)
            end
          end
          if block
            definition_execute_class_closure(block,target,generated,[target])
          end
          return target
        end
        if %w[class_eval module_eval class_exec module_exec].include?(name) && block && keywords.empty?
          core_arity!(arguments,0) if name.end_with?('eval')
          code=obj(block)
          return definition_execute_class_closure(block,receiver,owner,name.end_with?('eval') ? [receiver] : arguments)
        end
        if name=='class' && arguments.empty?
          return class_value(@classes.fetch(owner)['module'] ? 'Module' : 'Class')
        end
        if name=='freeze' && arguments.empty?
          @classes.fetch(owner)['frozen']=true
          singleton=@classes.fetch(owner)['singleton_class']
          @classes[singleton]['frozen']=true if singleton && @classes[singleton]
          return receiver
        end
        return !!@classes.fetch(owner)['frozen'] if name=='frozen?' && arguments.empty?
        if name=='attr' && keywords.empty?
          core_arity!(arguments,1..2)
          selector=method_value_selector(arguments[0],record,ins)
          core_error('NameError',"invalid attribute name #{selector}") unless /\A[^\W\d]\w*\z/u.match?(selector)
          definition_accessor(owner,selector,false)
          definition_accessor(owner,selector,true) if arguments.length==2 && core_truth(arguments[1])
          return nil
        end
        if %w[attr_reader attr_writer attr_accessor].include?(name) && keywords.empty?
          arguments.each do |arg|
            selector=method_value_selector(arg,record,ins)
            core_error('NameError',"invalid attribute name #{selector}") unless /\A[^\W\d]\w*\z/u.match?(selector)
            definition_accessor(owner,selector,false) unless name=='attr_writer'
            definition_accessor(owner,selector,true) unless name=='attr_reader'
          end
          return allocate('Array','elements'=>arguments)
        end
        if name=='alias_method' && keywords.empty?
          core_arity!(arguments,2)
          return definition_alias(owner,*arguments.map{|arg|method_value_selector(arg,record,ins)})
        end
        if %w[include prepend].include?(name) && keywords.empty?
          core_error('ArgumentError','wrong number of arguments') if arguments.empty?
          core_mutable!(@classes[owner])
          arguments.reverse_each do |arg|
            included=core_object(arg)
            core_error('TypeError','wrong argument type (expected Module)') unless included && included['kind']=='ClassRef' && @classes.dig(included['name'],'module')
            module_name=included['name']
            core_error('ArgumentError','cyclic include detected') if definition_ancestors(module_name).include?(owner)
            values=(@classes[owner][name=='prepend' ? 'prepends' : 'includes'] ||= [])
            opposite=@classes[owner][name=='prepend' ? 'includes' : 'prepends'] || []
            # Ruby keeps the first placement of a module in the ancestor
            # chain. In particular, include-then-prepend and prepend-then-
            # include must not reorder an already present module.
            unless values.include?(module_name) || opposite.include?(module_name)
              name=='prepend' ? values.unshift(module_name) : values << module_name
            end
            hook_owner=@classes.dig(module_name,'singleton_class')
            hook=hook_owner && lookup_instance_method(hook_owner,name=='prepend' ? 'prepended' : 'included')
            definition_invoke_hook(hook_owner,name=='prepend' ? 'prepended' : 'included',arg,[receiver]) if hook
          end
          return receiver
        end
      end
      # Native aliases bypass later Ruby redefinitions of the original name.
      klass=singleton || (object && object['kind']=='ClassRef' ? 'Class' : core_class(receiver))
      key=definition_ancestors(klass).find{|ancestor|!method_value_native_lookup?(ancestor,name) && (@methods.key?(ancestor+'#'+name) || @method_native_aliases.key?(ancestor+'#'+name))}
      if key && (native=@method_native_aliases[key+'#'+name])
        previous_native_context=@method_value_native_context
        actual_owner=method_value_native_dispatch_owner(receiver)
        @method_value_native_context={receiver:receiver,selector:native['name'],owners:definition_ancestors(actual_owner)}
        begin
          return dispatch(receiver,native['name'],arguments,record,ins.merge(method_value_native_dispatch:true),block:block,keywords:keywords)
        ensure
          @method_value_native_context=previous_native_context
        end
      end
      if %w[instance_eval instance_exec].include?(name) && block
        core_arity!(arguments,0) if name=='instance_eval'
        code=obj(block)
        return execute(code.fetch('irep'),receiver,name=='instance_eval' ? [receiver] : arguments,closure:block,keywords:keywords)
      end
      if name=='singleton_class' && arguments.empty?
        return class_value(definition_singleton(receiver))
      end
      begin
        super
      rescue Unsupported => error
        raise unless (error.message.include?('dispatch ') && error.message.end_with?("##{name}")) || error.message.include?('keywords require a known guest method or constructor')
        raise if definition_known_method?(receiver,name)
        if name!='method_missing'
          owner=object && object['singleton_class'] || core_class(receiver)
          hook_owner=@classes.key?(owner) && definition_ancestors(owner).find{|ancestor|@methods.key?(ancestor+'#method_missing')}
          hook=hook_owner && @methods[hook_owner+'#method_missing']
          if hook
            return definition_invoke_hook(hook_owner,'method_missing',receiver,[intern_symbol(name)]+arguments,block:block,keywords:keywords)
          end
        end
        missing=initializer_exception('NoMethodError', "undefined method '#{name}' for #{definition_receiver_description(receiver)}")
        exception=obj(missing.value)
        exception['name']=intern_symbol(name)
        exception['args']=allocate('Array','elements'=>arguments.dup)
        exception['receiver']=receiver
        raise missing
      end
    end

    def initializer_catch_tag_same?(left,right)
      return left==right unless left.is_a?(Hash) && right.is_a?(Hash)
      return left['symbol']==right['symbol'] if left.key?('symbol') && right.key?('symbol')
      return left['ref']==right['ref'] if left.key?('ref') && right.key?('ref')
      left==right
    end

    def definition_roots
      @global_variables.values+@method_closures.values+@classes.values.filter_map{|entry|value=entry['singleton_of'];value if value.is_a?(Hash) && value.key?('ref')}+[@main_object].compact+@classes.values.flat_map{|entry|%w[class_variables constants ivars].flat_map{|key|entry.fetch(key,{}).values}}
    end

    def snapshot
      @object_graph_used=true if !@global_variables.empty? || @classes.values.any?{|entry|entry['module'] || entry['constants'] || entry['class_variables'] || entry['ivars']} || !@method_native_aliases.empty? || !@method_closures.empty?
      data=super
      if @installed_core_methods
        core=@installed_core_methods.select{|name,id|data['methods'][name]==id}
        data['methods']=data['methods'].reject{|name,id|core[name]==id}
        data['core_methods']=core unless core.empty?
      end
      data['core_records_roots']=@installed_core_roots.dup if @installed_core_roots
      data['method_closures']=@method_closures.dup unless @method_closures.empty?
      data['method_definition_names']=@method_definition_names.dup unless @method_definition_names.empty?
      data['method_definition_tokens']=@method_definition_tokens.dup unless @method_definition_tokens.empty?
      data['method_ruby2_keywords']=@method_ruby2_keywords.dup unless @method_ruby2_keywords.empty?
      data['irep_ruby2_keywords']=@irep_ruby2_keywords.dup unless @irep_ruby2_keywords.empty?
      data['global_variables']=@global_variables.dup unless @global_variables.empty?
      data['guest_environment']={'version'=>1,'keys'=>@guest_environment_values.keys.sort,
        'runtime_injection'=>'not_implemented'} if @guest_environment_ref
      data['method_native_aliases']=Marshal.load(Marshal.dump(@method_native_aliases)) unless @method_native_aliases.empty?
      data['irep_nesting']=@record_nesting.transform_keys(&:to_s) unless @record_nesting.empty?
      data['irep_owners']=@record_owners.transform_keys(&:to_s) unless @record_owners.empty?
      data
    end
  end
  GuestVM.prepend(GuestCoreDefinitions)

end
