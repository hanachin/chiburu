# frozen_string_literal: true
require_relative 'super_call_lowering'
require_relative 'missing_selector_flow'
module ChiburuPrototype
  # AOT-only normalization. The original decoded catalog/RITE remains the VM
  # input after a refusal. No guest method definition or bootstrap execution.
  class MissingMethodAotLowering
    SENDS=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    # Object's inherited public/private selectors, verified against the mruby
    # 4.0.0 reference build. Reserved selectors never become missing calls.
    OBJECT_SELECTORS=%w[! != !~ <=> == === __ENCODING__ __case_eqq __id__ __method_recursive? __send__ __to_int class clone define_singleton_method dup enum_for eql? equal? extend freeze frozen? hash inspect instance_eval instance_exec instance_of? instance_variable_defined? instance_variable_get instance_variable_set instance_variables is_a? itself kind_of? method methods nil? object_id private_methods protected_methods public_methods public_send remove_instance_variable respond_to? send singleton_class singleton_method singleton_methods tap then to_enum to_s yield_self Array Complex Float Hash Integer Rational String __callee__ __method__ ` binding block_given? caller catch eval fail format gets global_variables initialize initialize_copy iterator? lambda local_variables loop method_missing open p print printf proc putc puts raise rand readline readlines respond_to_missing? singleton_method_added singleton_method_removed singleton_method_undefined sprintf srand throw].freeze
    # Shared, public Object/Kernel queries only. The capture catalog has no
    # visibility metadata; private/native-only queries remain a refusal.
    PUBLIC_OBJECT_QUERIES=%w[! != !~ <=> == === __id__ __send__ class clone define_singleton_method dup enum_for eql? equal? extend freeze frozen? hash inspect instance_eval instance_exec instance_of? instance_variable_defined? instance_variable_get instance_variable_set instance_variables is_a? itself kind_of? method methods nil? object_id private_methods protected_methods public_methods public_send remove_instance_variable respond_to? send singleton_class singleton_method singleton_methods tap then to_enum to_s yield_self].freeze
    def self.apply(snapshot)
      return snapshot unless snapshot['schema_version']==4 && (snapshot.key?('method_visibility') || snapshot['ireps'].any?{|r|r['symbols'].any?{|name|%w[NoMethodError NameError respond_to?].include?(name)}} || snapshot['methods'].keys.any?{|key|%w[method_missing respond_to_missing?].include?(key.split('#',2).last)})
      new(Marshal.load(Marshal.dump(snapshot))).apply
    end
    def initialize(copy)
      @copy=copy;@methods=copy.fetch('aot_lookup_methods',copy.fetch('methods'));@objects=copy['objects'];@by_id=@objects.to_h{|object|[object['id'],object]};@self_classes={};@sites=[];@specializations={}
      @explicit_private_hook_call=copy['ireps'].any?{|r|r['instructions'].any?{|ins|%w[SEND SEND0 SENDB].include?(ins['op']) && r['symbols'][ins['args'][1]]=='respond_to_missing?'}}
      @generator=WatGenerator.allocate
      {snapshot:copy,ireps:copy['ireps'],objects:@objects,object_by_id:@by_id,methods:copy['methods']}.each{|name,value|@generator.instance_variable_set("@#{name}",value)}
      @methods.each do |key,id|
        owner,selector=key.split('#',2)
        classes=copy['classes'].keys.select{|klass|ordinary?(klass) && lookup(klass,selector)&.last==id}
        @self_classes[id]=(@self_classes[id] || [])|classes unless classes.empty?
      end
      @objects.select{|object|object['kind']=='Closure'}.each do |closure|
        object=@by_id[closure.dig('self','ref')];next unless object && ordinary?(object['class'])
        @self_classes[closure['irep']]=(@self_classes[closure['irep']] || [])|[object['class']]
      end
      loop do
        prior=Marshal.load(Marshal.dump(@self_classes))
        copy['ireps'].each{|record|record['instructions'].each{|ins|if %w[BLOCK LAMBDA].include?(ins['op']);id=record['children'][ins['args'][1]];@self_classes[id]=(@self_classes[id] || [])|Array(@self_classes[record['id']]);end}}
        break if prior==@self_classes
      end
    end
    def ordinary?(klass)
      seen=[]
      while klass && klass!='Object'
        return false if seen.include?(klass)
        meta=class_meta!(klass)
        return false if meta['builtin']
        seen << klass;klass=parent(klass)
      end
      klass=='Object'
    end
    def class_meta!(klass)
      @copy['classes'][klass] || raise(Unsupported,"missing-method class #{klass.inspect} is absent from the captured class catalog")
    end
    def parent(klass)
      id=class_meta!(klass)['super'];@copy['classes'].find{|_,meta|meta['id']==id}&.first
    end
    def lookup(klass,selector)
      seen=[]
      while klass
        raise Unsupported,'missing-method lookup has cyclic ancestry' if seen.include?(klass)
        seen<<klass;id=@methods[klass+'#'+selector];return [klass,id] if id
        klass=parent(klass)
      end
      nil
    end
    def symbol(record,name)
      record['symbols'].index(name) || record['symbols'].length.tap{record['symbols'] << name}
    end
    def definition(record,register,pc)
      @generator.proc_api_unique_definition(record,register,pc)
    end
    def receivers(record,ins)
      return Array(@self_classes[record['id']]) if ins['op'].start_with?('SSEND')
      classes_for(record,ins['args'][0],ins['pc'])
    end
    def classes_for(record,register,pc)
      @receiver_stack ||= []
      key=[record['id'],register,pc]
      return [] if @receiver_stack.include?(key)
      @receiver_stack << key
      begin
        classes_for_inner(record,register,pc)
      ensure
        @receiver_stack.pop
      end
    end
    def classes_for_inner(record,register,pc)
      return Array(@self_classes[record['id']]) if register==0
      source=definition(record,register,pc)
      unless source
        roots=@generator.app_reaching_reference_definitions(record,register,pc,parameters:true).uniq
        return [] unless roots.length==1 && roots.first && roots.first['op']=='APPPARAMETER'
        return formal_receiver_classes(record,roots.first['args'][0])
      end
      case source['op']
      when 'LOADSELF' then Array(@self_classes[record['id']])
      when 'GETIV'
        field=record['symbols'][source['args'][1]]
        return [] if @copy['ireps'].any?{|r|!@methods.any?{|key,id|id==r['id'] && key.end_with?('#initialize')} && r['instructions'].any?{|op|op['op']=='SETIV' && r['symbols'][op['args'][1]]==field}}
        owners=Array(@self_classes[record['id']]);objects=@objects.select{|o|o['kind']=='Instance' && owners.include?(o['class'])};return [] if objects.empty?
        values=objects.map{|o|@by_id[o.dig('ivars',field,'ref')]}
        return [] unless values.all?{|o|o && o['kind']=='Instance' && ordinary?(o['class'])}
        values.map{|o|o['class']}.uniq
      when 'SEND','SEND0'
        return [] unless record['symbols'][source['args'][1]]=='new'
        const=definition(record,source['args'][0],source['pc']);return [] unless const && const['op']=='GETCONST'
        klass=record['symbols'][const['args'][1]];ordinary?(klass) ? [klass] : []
      else [] end
    end
    def formal_receiver_classes(record,register)
      entry=record['instructions'].first
      return [] unless entry && entry['op']=='ENTER'
      spec=ClosureValues::PositionalEntry.decode(entry['args'][0])
      return [] unless register.between?(1,spec[:required])
      names=@methods.select{|_,id|id==record['id']}.keys.map{|key|key.split('#',2).last}
      calls=@copy['ireps'].flat_map{|r|r['instructions'].filter_map{|ins|[r,ins] if SENDS.include?(ins['op']) && names.include?(r['symbols'][ins['args'][1]])}}
      return [] if calls.empty?
      classes=[]
      calls.each do |caller,ins|
        owners=receivers(caller,ins);return [] if owners.empty?
        next unless owners.any?{|klass|lookup(klass,caller['symbols'][ins['args'][1]])&.last==record['id']}
        raw=ins['op'].end_with?('0') ? 0 : ins['args'][2];count=raw&15
        return [] if count==15 || count<register
        values=classes_for(caller,ins['args'][0]+register,ins['pc']);return [] if values.empty?
        classes |= values
      end
      classes
    end
    def literal_name(record,register,pc)
      source=definition(record,register,pc);return nil unless source
      return record['symbols'][source['args'][1]] if source['op']=='LOADSYM'
      return [record['pool'][source['args'][1]].fetch('bytes')].pack('H*') if source['op']=='STRING'
      nil
    end
    def packed_selector_name(record,register,pc,seen=Set.new)
      key=[register,pc];return nil unless seen.add?(key)
      source=definition(record,register,pc);return nil unless source
      case source['op']
      when 'ARRAY'
        literal_name(record,source['args'][0],source['pc']) if source['args'][1]>0
      when 'ARRAY2'
        literal_name(record,source['args'][1],source['pc']) if source['args'][2]>0
      when 'ARYCAT','ARYPUSH'
        first=definition(record,source['args'][0],source['pc'])
        if source['op']=='ARYCAT' && first && first['op']=='LOADNIL'
          packed_selector_name(record,source['args'][0]+1,source['pc'],seen)
        else
          packed_selector_name(record,source['args'][0],source['pc'],seen)
        end
      end
    end
    def sealed_world!(record,ins)
      raise Unsupported,'missing-method dispatch requires a stable method world' if @copy['ireps'].any?{|r|r['instructions'].any?{|op|op['op']=='SDEF' || (SENDS.include?(op['op']) && %w[initialize define_method define_singleton_method remove_method undef_method alias_method include prepend extend].include?(r['symbols'][op['args'][1]]))}}
      raise Unsupported,'request-time visibility changes require executable method-world support' if @copy['ireps'].any?{|r|(@self_classes.key?(r['id']) || r['symbols'].include?('module_function')) && r['instructions'].any?{|op|SENDS.include?(op['op']) && %w[private protected public module_function].include?(r['symbols'][op['args'][1]])}}
      raise Unsupported,'visibility declarations require captured visibility metadata' if !@copy.key?('method_visibility') && @copy['ireps'].any?{|r|r['symbols'].any?{|name|%w[private protected public].include?(name)}}
      raise Unsupported,'missing-method dispatch requires sealed Object core lookup' if @copy['classes']['Object']['reopened']
    end
    def specialized_hook(classes,hook,name,argc=nil,start_owner:nil,reason:'undefined',implicit_zero:false)
      found=start_owner ? [lookup(start_owner,hook)] : classes.map{|klass|lookup(klass,hook)}.uniq
      return nil unless found.length==1 && found.first
      owner,source_id=found.first;key=[owner,source_id,name,argc,reason,implicit_zero]
      return @specializations[key] if @specializations.key?(key)
      raise Unsupported,'missing-method specialization budget exceeded' if @specializations.length>=256
      source=@copy['ireps'].fetch(source_id)
      spec=ClosureValues::PositionalEntry.decode(source['instructions'].first['args'][0])
      rest_selector=spec[:required]==0 && spec[:optional]==0 && spec[:post]==0 && spec[:rest]==1 && (argc.nil? || argc>0)
      return hook if spec[:required]<1 && !rest_selector
      hidden="__chiburu_missing_#{source_id}_#{@specializations.length}"
      raise Unsupported,'missing-method internal selector collision' if @copy['ireps'].any?{|record|record['symbols'].include?(hidden)} || @methods.keys.any?{|method|method.end_with?('#'+hidden)}
      clone_tree=lambda do |record|
        clone=Marshal.load(Marshal.dump(record));clone['id']=@copy['ireps'].length;@copy['ireps'] << clone
        clone['children']=record['children'].map{|child|clone_tree.call(@copy['ireps'].fetch(child))['id']};clone
      end
      clone=clone_tree.call(source);@copy['ireps'].first['children'] << clone['id']
      clone['missing_method_specialization']={'source_irep'=>source_id,'owner'=>owner,'hook'=>hook,'selector'=>name,'missing_reason'=>reason,'implicit_zero'=>implicit_zero}
      @self_classes[clone['id']]=classes
      if rest_selector
        clone['instructions'].first['args'][0]|=1
        clone['missing_rest_selector_entry']=true
        clone['missing_rest_selector_dynamic']=true if argc.nil?
      end
      if (rest_selector || spec[:optional]>0 || (spec[:rest]>0 && source['instructions'].any?{|op|op['op']=='SUPER' && (op['args'][1]&15)==15} && source['instructions'].none?{|op|op['op']=='ARGARY'})) && argc && !ClosureValues::PositionalEntry.arity_error(spec,argc,strict:true)
        @generator.app_lower_positional_entry!(clone,argc)
        spec=ClosureValues::PositionalEntry.decode(clone['instructions'].first['args'][0])
      end
      specialize_name!(clone,name,spec) unless clone['missing_rest_selector_dynamic']
      @copy['methods'][owner+'#'+hidden]=clone['id'];@specializations[key]=hidden
      lower_rest_super!(clone) if rest_selector
      lower_hook_super!(clone,owner,hook,name,classes,reason,implicit_zero)
      hidden
    end
    # The normalized entry builds the original rest array from fresh registers.
    # Expand only untouched arrays: calls or writes can mutate an alias, so an
    # element fact is not inferred across those operations.
    def rest_array_stable?(record,start,limit)
      return false unless record.fetch('catch_handlers',[]).empty?
      list=record['instructions']
      return false if list.each_with_index.any? do |op,index|
        %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op['op']) &&
          (op['aot_jump_target'] || @generator.jump_target(op,list[index+1]&.fetch('pc') || record['ilen']))<=op['pc']
      end
      list.none? do |op|
        op['pc']>start && op['pc']<limit &&
          (SENDS.include?(op['op']) || %w[SUPER SETIDX ASET SETUPVAR SETIV ARYPUSH].include?(op['op']) ||
           (op['op']=='ARYCAT' && definition(record,op['args'][0],op['pc'])&.fetch('op')!='LOADNIL'))
      end
    end
    def rest_super_elements(record,register,pc,limit=pc)
      source=definition(record,register,pc);return nil unless source
      if source['op']=='ARYCAT'
        first=definition(record,source['args'][0],source['pc'])
        return nil unless first && first['op']=='LOADNIL'
        return rest_super_elements(record,source['args'][0]+1,source['pc'],limit)
      end
      return nil unless source['op']=='ARRAY2'
      start,count=source['args'][1,2]
      return nil unless rest_array_stable?(record,source['pc'],limit)
      values=count.times.map{|i|start+i}
      return nil unless values.all?{|reg|definition(record,reg,pc)==definition(record,reg,source['pc'])}
      values
    end
    def literal_packed_argc(record,register,pc,limit=pc,seen=Set.new)
      return nil unless seen.add?([register,pc])
      source=definition(record,register,pc);return nil unless source
      if source['op']=='ARYCAT'
        first=definition(record,source['args'][0],source['pc'])
        return nil unless first && first['op']=='LOADNIL'
        return literal_packed_argc(record,source['args'][0]+1,source['pc'],limit,seen)
      end
      return nil unless %w[ARRAY ARRAY2].include?(source['op'])
      return nil unless rest_array_stable?(record,source['pc'],limit)
      source['args'][source['op']=='ARRAY' ? 1 : 2]
    end
    def lower_rest_super!(record)
      changes={};proofs=missing_selector_flow(record)
      record['instructions'].each do |ins|
        next unless ins['op']=='SUPER' && (ins['args'][1]&15)==15
        a,raw=ins['args'];pairs=[];argary=definition(record,a+1,ins['pc'])
        packed=argary && argary['op']=='ARGARY'
        if packed
          layout=argary['args'][1]
          next unless (layout&15)==0 && ((layout>>11)&63)==0 && ((layout>>10)&1)==1 && ((layout>>5)&31)==0
          values=rest_super_elements(record,1,argary['pc'])
          kw=((layout>>4)&1)==1 ? 2 : nil
          block=kw ? 3 : 2
          forwarded_block=a+2+(kw ? 1 : 0)
          block_source=definition(record,forwarded_block,ins['pc'])
          # mruby can explicitly clear the block after ARGARY (notably an
          # implicit keyword super without an explicit block formal).
          block=forwarded_block if block_source && block_source['op']=='LOADNIL' && block_source['pc']>argary['pc']
        else
          values=rest_super_elements(record,a+1,ins['pc'])
          kw=(raw>>4)==15 ? a+2 : nil
          pairs=(raw>>4).between?(1,14) ? ((a+2)...(a+2+(raw>>4)*2)).to_a : []
          block=a+2+(kw ? 1 : pairs.length)
        end
        current_array=nil
        if !values && proofs.dig(ins['pc'],:name) && (length=proofs.dig(ins['pc'],:argc)) && length.between?(1,14)
          current_array=packed ? 1 : a+1
          values=Array.new(length)
        end
        next unless values
        next if values.length>=15
        base=record['nregs'];record['nregs']+=values.length+pairs.length+3
        seq=values.each_with_index.map{|reg,i|current_array ? {'op'=>'AREF','args'=>[base+1+i,current_array,i],'missing_current_argument'=>true} : {'op'=>'MOVE','args'=>[base+1+i,reg]}}
        seq[0]={'op'=>'LOADSYM','args'=>[base+1,symbol(record,proofs.dig(ins['pc'],:name))]} if current_array
        seq << {'op'=>'MOVE','args'=>[base+1+values.length,kw]} if kw
        pairs.each_with_index{|reg,i|seq << {'op'=>'MOVE','args'=>[base+1+values.length+i,reg]}}
        seq << {'op'=>'MOVE','args'=>[base+1+values.length+(kw ? 1 : pairs.length),block]}
        call=ins.merge('args'=>[base,values.length+(pairs.length/2<<4)])
        if kw
          raise Unsupported,'rest missing-hook keyword copy needs sealed Hash core' if lookup('Hash','dup')
          kwsource=definition(record,kw,ins['pc'])
          if kwsource && kwsource['op']=='HASHCAT'
            empty=definition(record,kwsource['args'][0],kwsource['pc'])
            if empty && empty['op']=='HASH' && empty['args'][1]==0
              changes[kwsource['pc']]=[{'op'=>'MOVE','args'=>[kwsource['args'][0],kwsource['args'][0]+1]}, {'op'=>'SEND0','args'=>[kwsource['args'][0],symbol(record,'dup')],'keyword_copy_source'=>kwsource['args'][0]+1}]
            end
          end
          call['dynamic_keyword_register']=base+1+values.length
          call['dynamic_block_register']=base+2+values.length
          seq << {'op'=>'SEND0','args'=>[call['dynamic_keyword_register'],symbol(record,'dup')],'keyword_copy_source'=>kw}
        end
        seq << call
        seq << {'op'=>'MOVE','args'=>[a,base]}
        changes[ins['pc']]=seq
        changes[argary['pc']]=[] if packed
      end
      @generator.proc_api_rewrite(record,changes) unless changes.empty?
    end
    def visibility(klass,name)
      while klass
        value=@copy.fetch('method_visibility',{})[klass+'#'+name];return value if value
        return %w[initialize initialize_copy initialize_dup initialize_clone respond_to_missing?].include?(name) ? 'private' : 'public' if @methods[klass+'#'+name]
        klass=parent(klass)
      end
      PUBLIC_OBJECT_QUERIES.include?(name) ? 'public' : OBJECT_SELECTORS.include?(name) ? 'private' : nil
    end
    def subclass?(klass,owner)
      while klass
        return true if klass==owner
        klass=parent(klass)
      end
      false
    end
    def callable?(record,ins,klass,name)
      kind=visibility(klass,name)
      return true if kind.nil? || kind=='public'
      return true if ins['op'].start_with?('SSEND')
      # CRuby permits a literal `self.private_method`, but not an alias of self.
      direct=@generator.last_register_def(record['instructions'],ins['args'][0],ins['pc'])
      return true if kind=='private' && direct && direct['op']=='LOADSELF'
      return false if kind=='private'
      owner=lookup(klass,name)&.first
      callers=Array(@self_classes[record['id']])
      owner && !callers.empty? && callers.all?{|caller|subclass?(caller,owner)} && subclass?(klass,owner)
    end
    def literal_truth(record,register,pc)
      op=definition(record,register,pc);return nil unless op
      return [false] if %w[LOADFALSE LOADNIL].include?(op['op'])
      return [true] if %w[LOADTRUE LOADSYM STRING LOADI LOADI8 LOADI16 LOADI32 LOADINEG LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7].include?(op['op'])
      nil
    end
    def native_missing_error(record,ins,name,classes,reason='undefined')
      raise Unsupported,'default method_missing needs one closed receiver class' unless classes.uniq.one?
      @native_missing=true
      @copy['symbols'] ||= []
      @copy['symbols'] << {'name'=>name,'id'=>(@copy['symbols'].map{|entry|entry['id']}.max || 0)+1} unless @copy['symbols'].any?{|entry|entry['name']==name}
      message="#{reason=='undefined' ? 'undefined' : reason} method `#{name}' for an instance of #{classes.first}"
      @retain_missing_fields ||= @copy['ireps'].any?{|r|r['instructions'].any?{|op|SENDS.include?(op['op']) && %w[args receiver].include?(r['symbols'][op['args'][1]])}}
      unless @retain_missing_fields
        return [{'op'=>'APPSPLATERROR','args'=>[ins['args'][0]],'array_size_error'=>message,'array_error_class'=>'NoMethodError','missing_error_details'=>{'selector'=>name,'reason'=>reason,'receiver_classes'=>classes}}]
      end
      a=ins['args'][0];raw=ins['op']=='SUPER' ? ins['args'][1] : ins['op'].end_with?('0') ? 0 : ins['args'][2];raw ||= 0
      positional=raw&15;keywords=ins['dynamic_keyword_register'] ? 15 : (raw>>4)&15
      base=record['nregs'];record['nregs']+=3
      seq=[{'op'=>(ins['op'].start_with?('SSEND') || ins['op']=='SUPER') ? 'LOADSELF' : 'MOVE','args'=>[base,a]}]
      # SUPER's first positional argument is the missing selector itself.
      skip=ins['op']=='SUPER' ? 1 : 0
      if (packed_super=ins['missing_super_argary'])
        front=(packed_super>>11)&63;rest=(packed_super>>10)&1;post=(packed_super>>5)&31
        raise Unsupported,'native missing super needs local selector' unless (front>0 || rest==1) && (packed_super&15)==0
        if front==0
          seq << {'op'=>'MOVE','args'=>[base+1,1]}
          seq << {'op'=>'APOST','args'=>[base+1,1,0]}
        else
          seq << {'op'=>'ARRAY2','args'=>[base+1,2,front-1]}
        end
        if rest==1 && front>0
          seq << {'op'=>'MOVE','args'=>[base+2,front+1]}
          seq << {'op'=>'ARYCAT','args'=>[base+1]}
        end
        post.times{|i|seq << {'op'=>'MOVE','args'=>[base+2,front+rest+1+i]};seq << {'op'=>'ARYPUSH','args'=>[base+1,1]}}
        ins['dynamic_keyword_register']=front+rest+post+1 if ((packed_super>>4)&1)==1
      elsif positional==15
        seq << {'op'=>'MOVE','args'=>[base+1,a+1]}
        seq << {'op'=>'APOST','args'=>[base+1,skip,0]}
        raise Unsupported,'native missing args copy needs sealed Array core' if lookup('Array','dup')
      else
        seq << {'op'=>'ARRAY2','args'=>[base+1,a+1+skip,[positional-skip,0].max]}
      end
      if keywords>0
        kw=a+1+(positional==15 ? 1 : positional)
        if keywords==15
          seq << {'op'=>'MOVE','args'=>[base+2,ins['dynamic_keyword_register'] || kw]}
          seq << {'op'=>'SEND0','args'=>[base+2,symbol(record,'dup')]}
          raise Unsupported,'native missing keyword copy needs sealed Hash core' if lookup('Hash','dup')
        else
          # HASH takes a contiguous window of key/value registers.
          seq << {'op'=>'MOVE','args'=>[base+2,kw]}
          record['nregs']=[record['nregs'],base+2+keywords*2].max
          (keywords*2).times{|i|seq << {'op'=>'MOVE','args'=>[base+2+i,kw+i]}}
          seq << {'op'=>'HASH','args'=>[base+2,keywords]}
        end
        if keywords==15
          record['nregs']=[record['nregs'],base+4].max
          raise Unsupported,'native missing keyword emptiness needs sealed Hash core' if lookup('Hash','empty?')
          seq << {'op'=>'MOVE','args'=>[base+3,base+2]}
          seq << {'op'=>'SEND0','args'=>[base+3,symbol(record,'empty?')]}
          seq << {'op'=>'JMPIF','args'=>[base+3,0],'aot_relative_target'=>2}
        end
        seq << {'op'=>'ARYPUSH','args'=>[base+1,1],'missing_arguments_append'=>true}
      end
      seq << {'op'=>'APPSPLATERROR','args'=>[a],'array_size_error'=>message,'array_error_class'=>'NoMethodError','missing_error_details'=>{'selector'=>name,'reason'=>reason,'receiver_classes'=>classes,'receiver_register'=>base,'arguments_register'=>base+1}}
      seq
    end
    def lower_hook_super!(record,owner,hook,name,classes,reason,implicit_zero)
      if record['instructions'].any?{|ins|ins['op']=='SUPER' && (lookup(parent(owner),hook) || (ins['args'][1]&15)!=15)}
        original=@copy['ireps'].fetch(record['missing_method_specialization']['source_irep'])['instructions'].first['args'][0]
        old_slot=AppKeywordEntry.decode(original)[:block_slot]
        enter=record['instructions'].first;enter['args'][0]|=1
        new_slot=AppKeywordEntry.decode(enter['args'][0])[:block_slot]
        @generator.proc_api_rewrite(record,{enter['pc']=>[enter,{'op'=>'MOVE','args'=>[old_slot,new_slot]}]}) if old_slot!=new_slot && (original&1)==0 && !record['missing_rest_selector_entry']
      end
      changes={};targets=[];list=record['instructions'];proofs=missing_selector_flow(record)
      list.each_with_index do |ins,index|
        next unless ins['op']=='SUPER'
        a,count=ins['args'];p=count&15;prev=list[index-1]
        prev=definition(record,a+1,ins['pc']) if record['missing_rest_selector_entry'] && p==15
        packed=p==15 && prev && prev['op']=='ARGARY' && prev['args'][0]==a+1
        selector=packed ? (((prev['args'][1]>>11)&63)==0 && ((prev['args'][1]>>10)&1)==1 ? packed_selector_name(record,1,prev['pc']) : literal_name(record,1,prev['pc'])) : (p==15 ? packed_selector_name(record,a+1,ins['pc']) : literal_name(record,a+1,ins['pc']))
        selector=proofs.dig(ins['pc'],:name) if record['missing_rest_selector_entry'] && p==15
        raise Unsupported,'missing-hook super requires a proven selector argument' unless selector
        argc=packed ? (((prev['args'][1]>>10)&1)==0 ? ((prev['args'][1]>>11)&63)+((prev['args'][1]>>5)&31) : nil) : (p==15 ? nil : p)
        argc=proofs.dig(ins['pc'],:argc) if record['missing_rest_selector_entry'] && p==15
        found=lookup(parent(owner),hook)
        if found
          hidden=specialized_hook(classes,hook,selector,argc,start_owner:parent(owner),reason:reason,implicit_zero:implicit_zero)
          target=@copy['methods'][found.first+'#'+hidden]
          target ||= found.last if hidden==hook
          targets << target
          ins['missing_super_target']=target
        else
          changes[prev['pc']]=[] if packed
          ins['missing_super_argary']=prev['args'][1] if packed
          changes[ins['pc']]=hook=='respond_to_missing?' ? [{'op'=>'LOADFALSE','args'=>[a]}] : native_missing_error(record,ins,selector,classes,reason)
        end
      end
      record['missing_super_target']={'irep'=>targets.first,'owner'=>owner,'hook'=>hook} if targets.uniq.one?
      @generator.proc_api_rewrite(record,changes) unless changes.empty?
    end
    def specialize_name!(record,name,spec)
      # No implicit ENTER default-argument edges or exception edges are folded.
      # Ordinary calls forget constants: a called closure may mutate captured
      # locals. Only sealed Symbol equality is evaluated at compile time.
      if spec[:optional]==0 && record.fetch('catch_handlers',[]).empty?
        list=record['instructions'];by_pc=list.to_h{|ins|[ins['pc'],ins]};next_pc=list.each_with_index.to_h{|ins,index|[ins['pc'],list[index+1]&.fetch('pc') || record['ilen']]}
        states={list.first['pc']=>{1=>[:symbol,name]}};queue=[list.first['pc']]
        outgoing={};results={}
        until queue.empty?
          pc=queue.shift;ins=by_pc[pc];next unless ins
          values=states[pc].dup;a,b=ins['args'];op=ins['op'];known=nil
          case op
          when 'MOVE' then known=values[b];values.delete(a)
          when 'LOADSYM' then known=[:symbol,record['symbols'][b]]
          when 'LOADTRUE' then known=[:bool,true]
          when 'LOADFALSE' then known=[:bool,false]
          when 'LOADNIL' then known=[:nil,nil]
          when 'EQ'
            if values[a]&.first==:symbol && values[a+1]&.first==:symbol && lookup('Symbol','==').nil?
              known=[:bool,values[a]==values[a+1]]
            end
            values.delete(a)
          when *SENDS
            if %w[SEND SEND0].include?(op) && record['symbols'][b]=='==' && ins['args'][2]==1 && values[a]&.first==:symbol && values[a+1]&.first==:symbol && lookup('Symbol','==').nil?
              known=[:bool,values[a]==values[a+1]]
            else values.clear end
            values.delete(a)
          when 'ENTER','NOP','DEBUG','JMP','JMPUW','JMPIF','JMPNOT','JMPNIL','RETURN','RETSELF','RETNIL','SETIV','SETUPVAR'
          else values.delete(a) end
          values[a]=known if known;results[pc]=known
          dest=case op
          when 'JMP','JMPUW' then [@generator.jump_target(ins,next_pc[pc])]
          when 'JMPIF','JMPNOT','JMPNIL'
            literal=states[pc][a]
            if literal
              truth=literal.last!=false && !literal.last.nil?
              take=op=='JMPIF' ? truth : op=='JMPNOT' ? !truth : literal.last.nil?
              [take ? @generator.jump_target(ins,next_pc[pc]) : next_pc[pc]]
            else [next_pc[pc],@generator.jump_target(ins,next_pc[pc])] end
          when 'RETURN','RETSELF','RETNIL','RETURN_BLK','BREAK' then []
          else [next_pc[pc]] end
          outgoing[pc]=dest
          dest.each do |target|
            next unless by_pc.key?(target)
            joined=states.key?(target) ? states[target].select{|register,value|values[register]==value} : values.dup
            next if states[target]==joined
            states[target]=joined;queue << target
          end
        end
        reachable=[];work=[list.first['pc']]
        until work.empty?
          pc=work.shift;next if reachable.include?(pc);reachable << pc;work.concat(outgoing.fetch(pc,[]))
        end
        replacements={}
        list.each do |ins|
          pc=ins['pc']
          if !reachable.include?(pc)
            ins['op']='NOP';ins['args']=[]
            replacements[pc]=[]
          elsif %w[JMPIF JMPNOT JMPNIL].include?(ins['op']) && outgoing[pc].length==1
            replacements[pc]=outgoing[pc].first==next_pc[pc] ? [{'op'=>'NOP','args'=>[]}] : [{'op'=>'JMP','args'=>[0],'aot_jump_target'=>outgoing[pc].first}]
          elsif %w[EQ SEND].include?(ins['op']) && results[pc]&.first==:bool
            replacements[pc]=[{'op'=>results[pc].last ? 'LOADTRUE' : 'LOADFALSE','args'=>[ins['args'][0]]}]
          end
        end
        # proc_api_rewrite remaps original branches; use the selected target as
        # a JMP in the old catalog before asking it to relocate the CFG.
        list.each do |ins|
          item=replacements[ins['pc']]&.first
          next unless item && item['op']=='JMP'
          target=item.delete('aot_jump_target');ins['op']='JMP';ins['args']=[(target-next_pc[ins['pc']])&65535];replacements.delete(ins['pc'])
        end
        @generator.proc_api_rewrite(record,replacements)
      end
      enter=record['instructions'].first
      @generator.proc_api_rewrite(record,{enter['pc']=>[enter,{'op'=>'LOADSYM','args'=>[1,symbol(record,name)]}]}) if spec[:optional]==0
    end
    def missing_call(record,ins,name,hook)
      a=ins['args'][0];raw=ins['op'].end_with?('0') ? 0 : ins['args'][2];p=raw&15;k=(raw>>4)&15
      packed=p==15 || p==14;kwslots=k==15 ? 1 : 2*k;block=ins['op'].end_with?('B');oldpos=p==15 ? 1 : p
      base=record['nregs'];seq=[ins['op'].start_with?('SSEND') ? {'op'=>'LOADSELF','args'=>[base]} : {'op'=>'MOVE','args'=>[base,a]}]
      if packed
        seq << {'op'=>'LOADSYM','args'=>[base+1,symbol(record,name)]};seq << {'op'=>'ARRAY','args'=>[base+1,1]}
        seq << (p==15 ? {'op'=>'MOVE','args'=>[base+2,a+1]} : {'op'=>'ARRAY2','args'=>[base+2,a+1,p]})
        seq << {'op'=>'ARYCAT','args'=>[base+1]};newpos=1;count=(raw&240)|15
      else
        seq << {'op'=>'LOADSYM','args'=>[base+1,symbol(record,name)]}
        p.times{|i|seq << {'op'=>'MOVE','args'=>[base+2+i,a+1+i]}};newpos=p+1;count=(raw&240)|newpos
      end
      (kwslots+(block ? 1 : 0)).times{|i|seq << {'op'=>'MOVE','args'=>[base+1+newpos+i,a+1+oldpos+i]}}
      record['nregs']=base+newpos+kwslots+(block ? 1 : 0)+2
      call={'op'=>block ? 'SENDB' : 'SEND','args'=>[base,symbol(record,hook),count],'missing_method_origin'=>{'selector'=>name,'source_pc'=>ins['pc']}}
      targets=@copy['methods'].select{|key,_|key.end_with?('#'+hook)}.values.uniq
      call['missing_method_origin']['target']=targets.first if hook.start_with?('__chiburu_missing_') && targets.one?
      if packed && k.between?(1,14)
        keyword_register=base+1+newpos
        seq << {'op'=>'HASH','args'=>[keyword_register,k]}
        call['args'][2]&=15
        call['dynamic_keyword_register']=keyword_register
        call['dynamic_block_register']=keyword_register+kwslots if block
      end
      if k==15
        # Keep a separate, owned keyword channel even after relocating the
        # argument window. Existing keyword-entry analysis proves Hash core.
        keyword_register=base+1+newpos
        seq << {'op'=>'SEND0','args'=>[keyword_register,symbol(record,'dup')],'keyword_copy_source'=>keyword_register}
        call['args'][2]&=15
        call['dynamic_keyword_register']=keyword_register
        call['dynamic_block_register']=keyword_register+1 if block
      end
      seq << call
      seq << {'op'=>'MOVE','args'=>[a,base]};seq
    end
    def query(record,ins,classes,force_false: false)
      a=ins['args'][0];argc=ins['op'].end_with?('0') ? 0 : ins['args'][2];return nil unless [1,2].include?(argc)
      name=literal_name(record,a+1,ins['pc']);return nil unless name
      return nil if classes.any?{|klass|lookup(klass,'respond_to?')}
      include_private=force_false || argc==1 ? [false] : literal_truth(record,a+2,ins['pc'])
      if classes.any?{|klass|visibility(klass,name) && visibility(klass,name)!='public'}
        unless include_private
          return nil unless classes.all?{|klass|(lookup(klass,name) || OBJECT_SELECTORS.include?(name)) && visibility(klass,name)!='public'}
          fallback=query(record,ins,classes,force_false:true);return nil unless fallback
          return [{'op'=>'JMPNOT','args'=>[a+2,0],'aot_relative_target'=>3},{'op'=>'LOADTRUE','args'=>[a]},{'op'=>'JMP','args'=>[0],'aot_relative_target'=>fallback.length+1}]+fallback
        end
      end
      presence=classes.map{|klass|(!!lookup(klass,name) || OBJECT_SELECTORS.include?(name)) && (visibility(klass,name)=='public' || include_private&.first)}.uniq
      return nil unless presence.length==1
      if presence.first
        return [{'op'=>'LOADTRUE','args'=>[a]}]
      end
      hooks=classes.map{|klass|lookup(klass,'respond_to_missing?')&.last}.uniq
      return nil unless hooks.length==1
      return [{'op'=>'LOADFALSE','args'=>[a]}] unless hooks.first
      base=record['nregs'];record['nregs']+=4
      seq=[ins['op'].start_with?('SSEND') ? {'op'=>'LOADSELF','args'=>[base]} : {'op'=>'MOVE','args'=>[base,a]}, {'op'=>'LOADSYM','args'=>[base+1,symbol(record,name)]}]
      seq << (argc==2 ? {'op'=>'MOVE','args'=>[base+2,a+2]} : {'op'=>'LOADFALSE','args'=>[base+2]})
      seq << {'op'=>'NOT','args'=>[base+2]};seq << {'op'=>'NOT','args'=>[base+2]}
      seq << {'op'=>'SEND','args'=>[base,symbol(record,specialized_hook(classes,'respond_to_missing?',name,2)),2]}
      seq << {'op'=>'NOT','args'=>[base]};seq << {'op'=>'NOT','args'=>[base]};seq << {'op'=>'MOVE','args'=>[a,base]};seq
    end
    def literal_send(record,ins,classes)
      raw=ins['op'].end_with?('0') ? 0 : ins['args'][2];p=raw&15;k=(raw>>4)&15
      return nil unless p.between?(1,14) && classes.all?{|klass|lookup(klass,record['symbols'][ins['args'][1]]).nil?}
      name=literal_name(record,ins['args'][0]+1,ins['pc']);return nil unless name && !OBJECT_SELECTORS.include?(name)
      public_only=record['symbols'][ins['args'][1]]=='public_send'
      reason=classes.all?{|klass|lookup(klass,name)} ? visibility(classes.first,name) : 'undefined'
      targets=classes.map{|klass|public_only && visibility(klass,name)!='public' ? nil : lookup(klass,name)}.uniq
      return nil unless targets.length==1
      hooks=classes.map{|klass|lookup(klass,'method_missing')&.last}.uniq;return nil unless targets.first || hooks.length==1
      a=ins['args'][0];slots=p-1+(k==15 ? 1 : k*2)+(ins['op'].end_with?('B') ? 1 : 0)
      prefix=slots.times.map{|i|{'op'=>'MOVE','args'=>[a+1+i,a+2+i]}}
      call=Marshal.load(Marshal.dump(ins));call['args'][1]=symbol(record,name);call['args'][2]=(raw&240)|(p-1)
      if targets.first
        prefix+[call]
      elsif hooks.first
        prefix+missing_call(record,call,name,specialized_hook(classes,'method_missing',name,p,reason:public_only ? reason : 'undefined'))
      else
        prefix+native_missing_error(record,call,name,classes,public_only ? reason : 'undefined')
      end
    end
    def apply
      root=@by_id[@copy['root_app_id']]
      raise Unsupported,'Rack call entry requires public visibility' if @copy.key?('method_visibility') && root && visibility(root['class'],'call')!='public'
      sealed_world!(nil,nil) if @copy.key?('method_visibility')
      @copy['ireps'].each do |record|
        replacements={}
        record['instructions'].each do |ins|
          next unless SENDS.include?(ins['op'])
          name=record['symbols'][ins['args'][1]];classes=receivers(record,ins)
          if @copy.key?('method_visibility') && classes.empty? && @methods.keys.any?{|key|owner,selector=key.split('#',2);selector==name && visibility(owner,name)!='public'} && !ins['op'].start_with?('SSEND')
            raise Unsupported,'nonpublic call requires a closed receiver proof'
          end
          next if classes.empty? || classes.any?{|klass|!ordinary?(klass)}
          access=classes.map{|klass|callable?(record,ins,klass,name)}.uniq
          raise Unsupported,'method visibility needs a uniform closed access decision' if access.length>1
          if @copy.key?('method_visibility') && access==[true] && classes.any?{|klass|lookup(klass,name) && visibility(klass,name)!='public'}
            ins['missing_lookup_proof']={'receiver_classes'=>classes,'receiver_register'=>(ins['op'].start_with?('SSEND') ? nil : ins['args'][0]),'selector'=>name}
          end
          sequence=nil;kind=nil
          if %w[send __send__ public_send].include?(name) && access==[true]
            sequence=literal_send(record,ins,classes);kind='literal-send-missing' if sequence
          elsif name=='respond_to?' && access==[true]
            sequence=query(record,ins,classes);kind='respond-to-missing' if sequence
          elsif classes.all?{|klass|(!OBJECT_SELECTORS.include?(name) && lookup(klass,name).nil?) || (lookup(klass,name) && !callable?(record,ins,klass,name))}
            hooks=classes.map{|klass|lookup(klass,'method_missing')&.last}.uniq
            reason=classes.all?{|klass|lookup(klass,name)} ? visibility(classes.first,name) : 'undefined'
            raw=ins['op'].end_with?('0') ? 0 : ins['args'][2]
            implicit_zero=ins['op'].start_with?('SSEND') && (raw&15)==0
            if hooks.length==1 && hooks.first
              sequence=missing_call(record,ins,name,specialized_hook(classes,'method_missing',name,(ins['op'].end_with?('0') ? 1 : (ins['args'][2]&15)==15 ? literal_packed_argc(record,ins['args'][0]+1,ins['pc'])&.+(1) : (ins['args'][2]&15)+1),reason:reason,implicit_zero:implicit_zero));kind='method-missing'
            elsif hooks.length==1
              sequence=native_missing_error(record,ins,name,classes,reason);kind='native-no-method-error'
            end
          end
          next unless sequence
          raw=ins['op'].end_with?('0') ? 0 : ins['args'][2]
          if (raw>>4)==15
            raise Unsupported,'missing keyword copy requires sealed Hash core' if lookup('Hash','dup') || lookup('Hash','merge!')
            width=(raw&15)==15 ? 1 : raw&15
            register=ins['args'][0]+width+1
            chain=[];adds=[];cursor=@generator.last_register_def(record['instructions'],register,ins['pc'])
            while cursor && %w[HASHCAT HASHADD].include?(cursor['op'])
              cursor['op']=='HASHCAT' ? chain.unshift(cursor) : adds.unshift(cursor)
              cursor=@generator.last_register_def(record['instructions'],register,cursor['pc'])
            end
            if cursor && cursor['op']=='HASH'
              chain.each do |copy|
                target=copy['args'][0]
                replacements[copy['pc']]=if chain.length==1 && adds.empty? && cursor['args'][1]==0
                  [{'op'=>'MOVE','args'=>[target,target+1]}]
                else
                  [{'op'=>'SEND','args'=>[target,symbol(record,'merge!'),1],'keyword_merge'=>true}]
                end
              end
              adds.each do |add|
                target,pairs=add['args'];scratch=record['nregs'];record['nregs']+=2*pairs+2
                ops=[{'op'=>'MOVE','args'=>[scratch,target]}]
                (pairs*2).times{|offset|ops << {'op'=>'MOVE','args'=>[scratch+1+offset,target+1+offset]}}
                ops << {'op'=>'HASH','args'=>[scratch+1,pairs]}
                ops << {'op'=>'SEND','args'=>[scratch,symbol(record,'merge!'),1],'keyword_merge'=>true}
                ops << {'op'=>'MOVE','args'=>[target,scratch]}
                replacements[add['pc']]=ops
              end
            end
          end
          sealed_world!(record,ins)
          sequence.first['missing_lookup_proof']={'receiver_classes'=>classes,'receiver_register'=>(ins['op'].start_with?('SSEND') ? nil : ins['args'][0]),'selector'=>name}
          replacements[ins['pc']]=sequence
          @sites << {'irep'=>record['id'],'source_pc'=>ins['pc'],'selector'=>name,'receiver_classes'=>classes,'kind'=>kind}
        end
        @generator.proc_api_rewrite(record,replacements)
        record['instructions'].each_with_index do |ins,index|
          next unless ins['aot_jump_target'] && %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
          ins['args'][%w[JMP JMPUW].include?(ins['op']) ? 0 : 1]=(ins['aot_jump_target']-index-1)&65535
        end
      end
      if @native_missing
        {'NameError'=>'StandardError','NoMethodError'=>'NameError'}.each do |name,base|
          raise Unsupported,'default missing exceptions require a sealed exception hierarchy' unless @copy['classes'][base] && @copy['classes'][base]['builtin'] && !@copy['classes'][base]['reopened']
          @copy['classes'][name] ||= {'id'=>@copy['classes'].values.map{|c|c['id']}.max+1,'super'=>@copy['classes'][base]['id'],'builtin'=>true}
          if name=='NoMethodError' && @copy['classes'][name]['builtin'] && !@copy['classes'][name]['reopened'] && @copy['classes'][name]['super']==@copy['classes']['StandardError']['id']
            @copy['classes'][name]['super']=@copy['classes'][base]['id']
          end
          raise Unsupported,'default missing exception class must be sealed' unless @copy['classes'][name]['builtin'] && !@copy['classes'][name]['reopened'] && @copy['classes'][name]['super']==@copy['classes'][base]['id']
        end
        @copy['native_missing_error_profile']=true
        @copy['native_missing_fields_profile']=true if @retain_missing_fields
      end
      @copy['missing_method_aot_active']=true
      @copy['missing_method_semantics']=(@native_missing || @copy.key?('method_visibility') || @copy['ireps'].any?{|r|r['missing_super_target']} ? 'ruby-visibility-mruby-missing-v3' : 'cruby-compatible-v1')
      @copy['missing_method_aot_sites']=@sites
      begin
        @methods.each{|method,id|@copy['ireps'][id]['aot_missing_template']=true if %w[method_missing respond_to_missing?].include?(method.split('#',2).last) && @copy['ireps'][id]['instructions'].any?{|op|op['op']=='SUPER'}}
        if @native_missing || @copy['ireps'].any?{|record|record['instructions'].any?{|ins|(ins['op']=='ENTER' && (ins['args'][0]&1)==1) || %w[BLOCK LAMBDA].include?(ins['op']) || (ins['missing_method_origin'] && ins['op'].end_with?('B'))}}
          ids=ClosureValues::CLASS_IDS.to_h{|name,_|[name,@copy['classes'].fetch(name).fetch('id')]}
          @copy['closure_codec']=ClosureValues::VERSION;@copy['closure_contract']=ClosureValues.manifest(class_ids:ids)
        end
      end
      @copy
    end
  end
  class WatGenerator
    alias_method :receiver_candidates_before_missing_fields, :app_receiver_candidates
    def app_receiver_candidates(record,register,pc,receiver,seen=Set.new)
      source=app_reference_definition(record,register,pc)
      if source && %w[SEND SEND0].include?(source['op']) && %w[args receiver].include?(symbol(record,source['args'][1])) && @snapshot['native_missing_fields_profile']
        exception=app_reference_definition(record,source['args'][0],source['pc'])
        return receiver_candidates_before_missing_fields(record,register,pc,receiver,seen) unless exception && exception['op']=='EXCEPT'
        key=[:missing_field,record['id'],register,pc];return [] if seen.include?(key)
        seen=seen.dup.add(key)
        field=symbol(record,source['args'][1])=='args' ? 'arguments_register' : 'receiver_register'
        return @ireps.flat_map do |producer|
          instructions(producer).filter_map{|op|[op,op['missing_error_details']] if op['missing_error_details']}.flat_map do |op,details|
            contexts=Array(@instance_receivers&.dig(producer['id'],'object_ids')).filter_map{|oid|@object_by_id[oid]}
            contexts=[receiver] if contexts.empty? && producer['id']==record['id']
            if contexts.empty? && field=='receiver_register'
              contexts=@object_by_id.values.select{|object|object['kind']=='Instance' && details['receiver_classes'].include?(object['class'])}
            end
            contexts.flat_map{|object|receiver_candidates_before_missing_fields(producer,details[field],op['pc'],object,seen.dup)}
          end
        end.uniq{|object|object['id']}
      end
      receiver_candidates_before_missing_fields(record,register,pc,receiver,seen)
    end
    def missing_exception_name_site?(record,ins,kind)
      return false unless @snapshot['native_missing_error_profile'] && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1]).then{|selector|%w[name args receiver].include?(selector)} && (ins['op']=='SEND0' || ins['args'][2]==0)
      atoms=kind.is_a?(TypeSet) ? kind.atoms : [kind]
      return false unless atoms==[:no_method_error]
      # Older native Array errors use a message-only layout. Refuse a mixed
      # profile rather than reading a field outside that allocation.
      @ireps.all?{|r|instructions(r).none?{|i|i['array_error_class']=='NoMethodError' && !i['missing_error_details']}}
    end
    alias_method :generate_before_missing_exception_exports, :generate
    def generate
      wat=generate_before_missing_exception_exports
      if @snapshot['native_missing_error_profile']
        id=@snapshot['classes'].fetch('NoMethodError')['id']
        wat=wat.sub(/\)\s*\z/,"(global (export \"_no_method_error_class\") i32 (i32.const #{id}))\n)")
        @manifest['native_missing_error']={'class_id'=>id,'layout'=>(@snapshot['native_missing_fields_profile'] ? 'guest-exception-message-name-args-receiver-v2' : 'guest-exception-message-name-v1'),'fields'=>(@snapshot['native_missing_fields_profile'] ? ['message','name','args','receiver'] : ['message','name']),'method_lookup'=>false}
      end
      wat
    end
    alias_method :initialize_before_missing_method_aot, :initialize
    def initialize(snapshot)
      initialize_before_missing_method_aot(SuperCallLowering.apply(MissingMethodAotLowering.apply(snapshot)))
    end
  end
end
