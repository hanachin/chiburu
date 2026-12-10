# frozen_string_literal: true
module ChiburuPrototype
  # Dynamic Reflection API for the request GuestVM. Kept separate from the
  # core dispatcher so guest-defined overrides remain the first choice.
  module GuestReflection
    METHOD_LIST_APIS = %w[methods public_methods private_methods protected_methods singleton_methods instance_methods public_instance_methods private_instance_methods protected_instance_methods].freeze
    CLASS_VARIABLE_APIS = %w[class_variable_defined? class_variable_get class_variable_set class_variables remove_class_variable].freeze
    CLASS_RELATIONS = %w[< <= > >= <=>].freeze
    REFLECTION_APIS = (METHOD_LIST_APIS + CLASS_VARIABLE_APIS + %w[included_modules define_singleton_method subclasses attached_object singleton_class? remove_method undef_method global_variables local_variables] + CLASS_RELATIONS).freeze
    REFLECTION_NATIVE_METHODS = {
      'Object'=>%w[methods public_methods private_methods protected_methods singleton_methods define_singleton_method global_variables local_variables singleton_class],
      'Module'=>%w[instance_methods public_instance_methods private_instance_methods protected_instance_methods included_modules class_variable_defined? class_variable_get class_variable_set class_variables remove_class_variable remove_method undef_method < <= > >= <=>],
      'Class'=>%w[subclasses attached_object singleton_class?]
    }.freeze

    def dispatch(receiver, name, arguments, record, ins, block:nil, keywords:[])
      return super unless REFLECTION_APIS.include?(name)
      return super unless keywords.empty?
      return super if reflection_guest_override?(receiver, name)

      object=core_object(receiver)
      native_owner=object && object['kind']=='ClassRef' ? (reflection_singleton_owner(object['name']) || (@classes.dig(object['name'],'module') ? 'Module' : 'Class')) : ((object && object['singleton_class']) || core_class(receiver))
      return super if native_owner && @classes.dig(native_owner,'removed_native_methods')&.include?(name)
      return super if CLASS_RELATIONS.include?(name) && (!object || object['kind']!='ClassRef')
      if METHOD_LIST_APIS.include?(name)
        return reflection_method_list(receiver,name,arguments,record,ins)
      end
      if CLASS_VARIABLE_APIS.include?(name)
        return reflection_class_variable(receiver,name,arguments,record,ins)
      end
      if name=='remove_method'
        owner=reflection_class_owner(receiver)
        return reflection_remove_method(receiver,owner,arguments,record,ins)
      end
      if name=='undef_method'
        owner=reflection_class_owner(receiver)
        return reflection_undef_method(receiver,owner,arguments,record,ins)
      end
      if name=='global_variables'
        core_arity!(arguments,0)
        return allocate('Array','elements'=>@global_variables.keys.map{|key|intern_symbol(key)}.sort_by{|value|@intern_symbols.key(value['symbol'])})
      end
      if name=='local_variables'
        core_arity!(arguments,0)
        current=@execution_ids.last
        record_state=current && @rite.records[current]
        names=record_state ? record_state.fetch(:local_names,[]).compact : []
        return allocate('Array','elements'=>names.map{|local|intern_symbol(local)})
      end
      case name
      when 'included_modules'
        owner=reflection_class_owner(receiver)
        core_arity!(arguments,0)
        values=definition_ancestors(owner).select{|ancestor|ancestor!=owner && @classes.dig(ancestor,'module')}
        return allocate('Array','elements'=>values.map{|entry|class_value(entry)})
      when 'define_singleton_method'
        return reflection_define_singleton_method(receiver,arguments,record,ins,block)
      when 'subclasses'
        owner=reflection_class_owner(receiver)
        core_error('TypeError','subclasses is only available for Class') if @classes.dig(owner,'module')
        core_arity!(arguments,0)
        values=@classes.filter_map do |candidate,entry|
          next if entry['module'] || entry['singleton_of'] || entry['super']!=@classes[owner]['id']
          class_value(candidate)
        end
        return allocate('Array','elements'=>values)
      when 'attached_object'
        owner=reflection_class_owner(receiver)
        attached=@classes.dig(owner,'singleton_of')
        core_error('TypeError','not a singleton class') unless attached
        core_arity!(arguments,0)
        return attached.is_a?(String) ? class_value(attached) : attached
      when 'singleton_class?'
        owner=reflection_class_owner(receiver)
        core_arity!(arguments,0)
        return !!@classes[owner]['singleton_of']
      when *CLASS_RELATIONS
        return reflection_class_relation(receiver,name,arguments)
      end
      super
    end

    def reflection_guest_override?(receiver,name)
      object=core_object(receiver)
      owner=if object && object['kind']=='ClassRef'
        reflection_singleton_owner(object['name']) || (@classes.dig(object['name'],'module') ? 'Module' : 'Class')
      else
        (object && object['singleton_class']) || core_class(receiver)
      end
      return false unless owner && @classes[owner]
      definition_ancestors(owner).any? do |ancestor|
        @methods.key?(ancestor+'#'+name) || @method_native_aliases.key?(ancestor+'#'+name)
      end
    end

    def reflection_singleton_owner(owner)
      singleton=@classes.dig(owner,'singleton_class')
      return singleton if singleton
      id=@classes.dig(owner,'super')
      while id
        parent=@classes.find{|_,entry|entry['id']==id}&.first
        break unless parent
        singleton=@classes.dig(parent,'singleton_class')
        return singleton if singleton
        id=@classes.dig(parent,'super')
      end
      nil
    end

    def reflection_class_owner(receiver)
      object=core_object(receiver)
      core_error('TypeError','class/module receiver required') unless object && object['kind']=='ClassRef' && @classes[object['name']]
      object['name']
    end

    def native_method_defined_at?(owner,name)
      return true if method_value_native_lookup?(owner,name)
      return false if @classes[owner].fetch('removed_native_methods',[]).include?(name)
      return true if REFLECTION_NATIVE_METHODS.fetch(owner,[]).include?(name)
      super
    end

    def reflection_method_list(receiver,name,arguments,record,ins)
      core_arity!(arguments,0..1)
      inherit=arguments.empty? || core_truth(arguments[0])
      object=core_object(receiver)
      if name.include?('instance_')
        owner=reflection_class_owner(receiver)
        chain=inherit ? definition_ancestors(owner) : [owner]
        visibility=name.start_with?('private_') ? 'private' : name.start_with?('protected_') ? 'protected' : name.start_with?('public_') ? 'public' : nil
        selectors=reflection_collect_instance_methods(chain,visibility)
      else
        singleton=if object && object['kind']=='ClassRef'
          reflection_singleton_owner(object['name'])
        else
          object && object['singleton_class']
        end
        singleton_chain=singleton ? definition_ancestors(singleton).take_while{|owner| @classes.dig(owner,'singleton_of') || @classes.dig(owner,'module')} : []
        singleton_chain=singleton_chain.take(1) unless inherit
        visibility=name.start_with?('private_') ? 'private' : name.start_with?('protected_') ? 'protected' : 'public'
        selectors=reflection_collect_instance_methods(singleton_chain,visibility)
        include_base=name!='singleton_methods' && (inherit || name!='methods')
        if include_base
          base=object && object['kind']=='ClassRef' ? (@classes.dig(object['name'],'module') ? 'Module' : 'Class') : core_class(receiver)
          base_chain=inherit ? definition_ancestors(base) : [base]
          base_visibility=name.start_with?('private_') ? 'private' : name.start_with?('protected_') ? 'protected' : 'public'
          selectors |= reflection_collect_instance_methods(base_chain,base_visibility)
        end
      end
      allocate('Array','elements'=>selectors.map{|selector|intern_symbol(selector)})
    end

    def reflection_collect_instance_methods(chain,visibility)
      selectors=[];processed=[]
      chain.each do |owner|
        names=[]
        @methods.each_key{|key|names << key.delete_prefix(owner+'#') if key.start_with?(owner+'#')}
        @method_native_aliases.each_key{|key|names << key.delete_prefix(owner+'#') if key.start_with?(owner+'#')}
        @method_visibility.each_key{|key|names << key.delete_prefix(owner+'#') if key.start_with?(owner+'#')}
        names.concat((GuestCoreDefinitions::NATIVE_DEFINITION_METHODS.fetch(owner,[])+@classes[owner].fetch('native_methods',[])).uniq.reject{|name|@classes[owner].fetch('removed_native_methods',[]).include?(name)})
        names.concat(REFLECTION_NATIVE_METHODS.fetch(owner,[]).reject{|name|@classes[owner].fetch('removed_native_methods',[]).include?(name)})
        names.concat(@classes[owner].fetch('undefined_methods',[]))
        names.uniq.each do |selector|
          next if processed.include?(selector)
          next if @classes[owner].fetch('undefined_methods',[]).include?(selector)
          method_owner=definition_ancestors(owner).find{|candidate|@methods.key?(candidate+'#'+selector) || @method_native_aliases.key?(candidate+'#'+selector) || native_method_defined_at?(candidate,selector)}
          visibility_shadow=@method_visibility.key?(owner+'#'+selector)
          next if method_owner && method_owner!=owner && !visibility_shadow
          processed << selector
          method_visibility=definition_method_visibility_on_owner(owner,selector)
          next if visibility ? method_visibility!=visibility : method_visibility=='private'
          selectors << selector unless selectors.include?(selector)
        end
      end
      selectors
    end

    def reflection_class_variable(receiver,name,arguments,record,ins)
      owner=reflection_class_owner(receiver)
      case name
      when 'class_variable_defined?'
        core_arity!(arguments,1..2)
        selector=reflection_class_variable_selector(arguments[0],record,ins)
        inherit=arguments.length<2 || core_truth(arguments[1])
        chain=inherit ? definition_ancestors(owner) : [owner]
        return chain.any?{|entry|@classes[entry].fetch('class_variables',{}).key?(selector)}
      when 'class_variable_get'
        core_arity!(arguments,1)
        selector=reflection_class_variable_selector(arguments[0],record,ins)
        entry=reflection_class_variable_entry(owner,selector)
        definition_name_error("uninitialized class variable #{selector} in #{owner}",selector) unless entry
        return @classes[entry].fetch('class_variables').fetch(selector)
      when 'class_variable_set'
        core_arity!(arguments,2)
        selector=reflection_class_variable_selector(arguments[0],record,ins)
        entry=reflection_class_variable_entry(owner,selector) || owner
        core_mutable!(@classes.fetch(entry))
        (@classes[entry]['class_variables'] ||= {})[selector]=arguments[1]
        return arguments[1]
      when 'class_variables'
        core_arity!(arguments,0..1)
        inherit=arguments.empty? || core_truth(arguments[0])
        chain=inherit ? definition_ancestors(owner) : [owner]
        names=chain.flat_map{|entry|@classes[entry].fetch('class_variables',{}).keys}.uniq
        return allocate('Array','elements'=>names.map{|selector|intern_symbol(selector)})
      when 'remove_class_variable'
        core_arity!(arguments,1)
        selector=reflection_class_variable_selector(arguments[0],record,ins)
        core_mutable!(@classes.fetch(owner))
        values=@classes[owner].fetch('class_variables',{})
        definition_name_error("class variable #{selector} not defined for #{owner}",selector) unless values.key?(selector)
        return values.delete(selector)
      end
    end

    def reflection_class_variable_selector(value,record,ins)
      selector=method_value_selector(value,record,ins)
      core_error('NameError',"`#{selector}' is not allowed as a class variable name") unless /\A@@[^\W\d]\w*\z/u.match?(selector)
      selector
    rescue Unsupported
      core_error('TypeError','class variable name must be Symbol or String')
    end

    def reflection_class_variable_entry(owner,selector)
      entries=definition_ancestors(owner).select{|entry|@classes[entry].fetch('class_variables',{}).key?(selector)}
      kinds=entries.map{|entry|!!@classes[entry]['module']}.uniq
      core_error('RuntimeError',"class variable #{selector} of #{owner} is overtaken") if kinds.length>1
      entries.last
    end

    def reflection_remove_method(receiver,owner,arguments,record,ins)
      core_arity!(arguments,1..)
      core_mutable!(@classes.fetch(owner))
      arguments.each do |argument|
        selector=method_value_selector(argument,record,ins)
        local=@methods.key?(owner+'#'+selector) || @method_native_aliases.key?(owner+'#'+selector) || native_method_defined_at?(owner,selector)
        definition_name_error("method `#{selector}' not defined in #{owner}",selector) unless local
        native_only=!@methods.key?(owner+'#'+selector) && !@method_native_aliases.key?(owner+'#'+selector) &&
          (native_method_defined_at?(owner,selector) || REFLECTION_NATIVE_METHODS.fetch(owner,[]).include?(selector))
        @methods.delete(owner+'#'+selector)
        @method_native_aliases.delete(owner+'#'+selector)
        @method_closures.delete(owner+'#'+selector)
        @method_visibility.delete(owner+'#'+selector)
        if native_only
          (@classes[owner]['removed_native_methods'] ||= []) << selector unless @classes[owner].fetch('removed_native_methods',[]).include?(selector)
        end
        singleton=definition_singleton(receiver)
        definition_invoke_hook(singleton,'method_removed',receiver,[intern_symbol(selector)]) if lookup_instance_method(singleton,'method_removed')
      end
      receiver
    rescue Unsupported
      core_error('TypeError','method name must be Symbol or String')
    end

    def reflection_undef_method(receiver,owner,arguments,record,ins)
      core_arity!(arguments,1..)
      core_mutable!(@classes.fetch(owner))
      arguments.each do |argument|
        selector=method_value_selector(argument,record,ins)
        exists=definition_ancestors(owner).any? do |entry|
          @methods.key?(entry+'#'+selector) || @method_native_aliases.key?(entry+'#'+selector) || native_method_defined_at?(entry,selector)
        end
        definition_name_error("undefined method `#{selector}'",selector) unless exists
        (@classes[owner]['undefined_methods'] ||= []) << selector unless @classes[owner].fetch('undefined_methods',[]).include?(selector)
        singleton=definition_singleton(receiver)
        definition_invoke_hook(singleton,'method_undefined',receiver,[intern_symbol(selector)]) if lookup_instance_method(singleton,'method_undefined')
      end
      receiver
    rescue Unsupported
      core_error('TypeError','method name must be Symbol or String')
    end

    def reflection_define_singleton_method(receiver,arguments,record,ins,block)
      core_arity!(arguments,1..2)
      core_error('ArgumentError','no keywords accepted') unless arguments.length<=2
      selector=method_value_selector(arguments[0],record,ins)
      object=core_object(receiver)
      immediate=receiver.nil? || receiver.equal?(true) || receiver.equal?(false)
      core_error('TypeError',"can't define singleton") unless immediate || (object && !object['kind'].match?(/\A(?:Integer|Float|Symbol)\z/))
      target=immediate ? @classes.fetch(core_class(receiver)) : object['kind']=='ClassRef' ? @classes.fetch(object['name']) : object
      core_mutable!(target)
      implementation=arguments.length>1 ? arguments[1] : block
      core_error('ArgumentError','define_singleton_method needs a block or method') unless implementation
      callable=core_object(implementation)
      core_error('TypeError','method body must be a Proc') unless callable && callable['kind']=='Closure'
      singleton=definition_singleton(receiver)
      code=callable.reject{|key,_|%w[id kind].include?(key)}
      body=allocate('Closure',code.merge('strict'=>true,'orphan'=>false,'method_definition'=>true))
      register_guest_method(singleton,selector,callable.fetch('irep'))
      @method_closures[singleton+'#'+selector]=body
      intern_symbol(selector)
    end

    def reflection_class_relation(receiver,name,arguments)
      owner=reflection_class_owner(receiver)
      core_arity!(arguments,1)
      candidate=core_object(arguments[0])
      return nil if name=='<=>' && (!candidate || candidate['kind']!='ClassRef')
      core_error('TypeError','comparison argument must be a class or module') unless candidate && candidate['kind']=='ClassRef' && @classes[candidate['name']]
      other=candidate['name']
      return name=='<=' || name=='>=' ? true : name=='<=>' ? 0 : false if owner==other
      owner_chain=definition_ancestors(owner)
      other_chain=definition_ancestors(other)
      cmp=if other_chain.include?(owner) then 1 elsif owner_chain.include?(other) then -1 else nil end
      return nil if name=='<=>' && cmp.nil?
      return nil if cmp.nil?
      case name
      when '<' then cmp<0
      when '<=' then cmp<=0
      when '>' then cmp>0
      when '>=' then cmp>=0
      when '<=>' then cmp
      end
    end
  end
  GuestVM.prepend(GuestReflection)
end
