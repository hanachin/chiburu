# frozen_string_literal: true
module ChiburuPrototype
  # Visibility is captured during initialization; AOT never searches a method
  # table at runtime. Defaults belong to an activation, not to the class.
  module GuestVisibility
    def initialize(bytes)
      super
      @method_visibility={};@visibility_frames=[]
      @visibility_profile=@rite.records.any?{|r|r[:instructions].any?{|ins|%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins[:op]) && %w[private protected public module_function].include?(r[:symbols][ins[:args][1]])}}
      @object_graph_used=true if @visibility_profile || @rite.records.any?{|r|r[:instructions].any?{|ins|%w[SEND SSEND].include?(ins[:op]) && r[:symbols][ins[:args][1]]=='respond_to?' && ins[:args][2]==2}}
      if @rite.records.any?{|r|r[:symbols].any?{|s|%w[NoMethodError NameError].include?(s)}}
        @object_graph_used=true
        closure_class_contract!
        %w[NameError NoMethodError].each do |name|
          @classes[name] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'builtin'=>true}
          @classes[name]['super']=@classes.fetch(name=='NameError' ? 'StandardError' : 'NameError')['id']
        end
      end
      # NameError is also raised by constant lookup even when the fixture does
      # not explicitly mention the class name.
      if @classes['Exception']
        @classes['StandardError'] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes['Exception']['id'],'builtin'=>true}
        @classes['NameError'] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes['StandardError']['id'],'builtin'=>true}
      end
      # The exception specification's ScriptError family is independent of
      # StandardError and is needed by ordinary rescue matching and constants.
      if @rite.records.any?{|r|r[:symbols].any?{|s|%w[ScriptError SyntaxError LoadError].include?(s)}}
        @classes['Exception'] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>1,'builtin'=>true}
        @classes['ScriptError'] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes['Exception']['id'],'builtin'=>true}
        %w[SyntaxError LoadError].each do |name|
          @classes[name] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes['ScriptError']['id'],'builtin'=>true}
        end
      end
    end
    def execute(id,self_value,arguments,**options)
      object=self_value.is_a?(Hash) && self_value['ref'] && obj(self_value)
      top_level=id==0 && object && object['main']
      fresh_scope=options.delete(:visibility_scope_new)
      closure=options[:closure] && obj(options[:closure])
      captured=!fresh_scope && closure && closure['visibility_scope']
      frame=if captured
        scope=obj(captured)
        raise Unsupported,'Closure visibility scope has wrong graph kind' unless scope['kind']=='VisibilityScope'
        scope
      else
        owner=top_level ? 'Object' : object && object['kind']=='ClassRef' ? object['name'] : nil
        default=top_level ? 'private' : 'public'
        allocate('VisibilityScope','owner'=>owner,'default'=>default,'self'=>self_value,'frozen'=>false).then{|ref|obj(ref)}
      end
      @visibility_frames << frame
      begin
        super(id,self_value,arguments,**options)
      ensure
        @visibility_frames.pop
      end
    end
    def register_guest_method(owner,selector,id)
      @methods[owner+'#'+selector]=id
      frame=@visibility_frames.last
      visibility=frame && frame['owner']==owner ? frame['default'] : 'public'
      visibility='private' if %w[initialize initialize_copy initialize_dup initialize_clone respond_to_missing?].include?(selector)
      @method_visibility[owner+'#'+selector]=visibility
    end
    def visibility_register_default_module_function(owner,selector,id)
      frame=@visibility_frames.last
      return unless frame && frame['owner']==owner && frame['module_function'] && @classes.dig(owner,'module')
      singleton=definition_singleton(class_value(owner))
      method_token=@method_definition_tokens[owner+'#'+selector]
      ruby2_keywords=@method_ruby2_keywords[owner+'#'+selector]
      register_guest_method(singleton,selector,id)
      @method_definition_tokens[singleton+'#'+selector]=method_token if method_token
      @method_ruby2_keywords[singleton+'#'+selector]=true if ruby2_keywords
    end
    def guest_visibility(owner,selector)
      while owner
        value=@method_visibility[owner+'#'+selector];return value if value
        return 'public' if @methods[owner+'#'+selector]
        parent=@classes.fetch(owner)['super'];owner=@classes.find{|_,c|c['id']==parent}&.first
      end
      nil
    end
    def guest_visibility_parent(owner)
      id=@classes.fetch(owner)['super'];@classes.find{|_,c|c['id']==id}&.first
    end
    def dispatch(receiver,name,arguments,record,ins,block:nil,keywords:[])
      object=receiver.is_a?(Hash) && receiver['ref'] && obj(receiver)
      if object && object['kind']=='ClassRef' && %w[private protected public].include?(name)
        unsupported(record,ins,'visibility declaration requires sealed Class API') if closed_guest_method('Class',name) || block || !keywords.empty?
        owner=object['name'];@visibility_profile=true
        if arguments.empty?
          frame=@visibility_frames.last
          unsupported(record,ins,'default visibility needs a lexical class activation') unless frame && frame['owner']==owner
          frame['default']=name
          frame['module_function']=false
        else
          arguments.each do |value|
            selector=method_value_selector(value,record,ins)
            unsupported(record,ins,'visibility target must be a defined guest method') unless closed_guest_method(owner,selector)
            @method_visibility[owner+'#'+selector]=name
          end
        end
        return receiver
      end
      if @visibility_profile && object && object['kind']=='Instance' && %w[SEND SEND0 SENDB].include?(ins[:op])
        visibility=guest_visibility(object['class'],name)
        if visibility=='private'
          a=ins[:args][0]
          prior=record[:instructions].reverse.find{|i|i[:pc]<ins[:pc] && i[:args][0]==a}
          unsupported(record,ins,'private bootstrap call requires missing-hook execution') unless prior && prior[:op]=='LOADSELF'
        elsif visibility=='protected'
          owner=object['class'];owner=guest_visibility_parent(owner) until !owner || @methods[owner+'#'+name]
          self_value=@visibility_frames.last && @visibility_frames.last['self']
          caller=self_value.is_a?(Hash) && self_value['ref'] && obj(self_value)
          klass=caller && caller['class'];klass=guest_visibility_parent(klass) until !klass || klass==owner
          unsupported(record,ins,'protected bootstrap call requires a caller ancestry proof') unless owner && klass==owner
        end
      end
      super(receiver,name,arguments,record,ins,block:block,keywords:keywords)
    end
    def snapshot
      data=super
      data['method_visibility']=@method_visibility.dup if @visibility_profile
      data
    end
  end
  GuestVM.prepend(GuestVisibility)
end
