# frozen_string_literal: true
require_relative 'runtime_functions'
require_relative '../chiburu/lib/capture_support'
module ChiburuPrototype
  module RubyIR
    # Shared target ABI, RITE relocation and linking. The caller supplies the
    # declaration runner and the heap into which the constants are published.
    module CoreInstallation
      def runtime_functions
        @runtime_functions ||= RuntimeFunctions.new(@rite.records)
      end

      def install_core(bytes)
        closure_class_contract!
        {'Float'=>'Numeric','Range'=>'Object','Symbol'=>'Object','Enumerable'=>'Object','Comparable'=>'Object','Module'=>'Object','Enumerator'=>'Object','NilClass'=>'Object','TrueClass'=>'Object','FalseClass'=>'Object'}.each do |name,parent|
          @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
        end
        %w[Enumerable Comparable Kernel].each{|name|@classes[name]['module']=true;@classes[name]['super']=nil}
        @classes['Class']['super']=@classes['Module']['id']
        {'TypeError'=>'StandardError','RangeError'=>'StandardError','ZeroDivisionError'=>'StandardError','IndexError'=>'StandardError','KeyError'=>'IndexError','NameError'=>'StandardError','NoMethodError'=>'NameError','RegexpError'=>'StandardError','ScriptError'=>'Exception','SyntaxError'=>'ScriptError','LoadError'=>'ScriptError','NotImplementedError'=>'ScriptError'}.each do |name,parent|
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
        offset = runtime_functions.append_owned(core.records, parent_id: 0, update_rlen: false) do |record|
          CoreOperations.annotate!(record)
        end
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
        install_core_declarations(offset)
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

    end
    module InitializationFixedBindings
      def install_core(bytes)
        super
        definitions={}
        @installed_core_methods.each do |name,id|
          owner,selector=name.split('#',2)
          next unless selector.start_with?(CoreFixedBindings::PREFIX)
          raise Unsupported,'duplicate internal selector' if definitions.key?(selector)
          definitions[selector]={'id'=>id,'owner'=>owner,'name'=>selector}
        end
        @core_fixed_definitions=definitions
        core_ids={};pending=@installed_core_roots.dup
        until pending.empty?
          id=pending.pop;next if core_ids[id];core_ids[id]=true
          pending.concat(@rite.records.fetch(id)[:children])
        end
        CoreFixedBindings.link!(@rite.records.select{|r|core_ids[r[:id]]},definitions)
        @methods.delete_if{|name,_|name.split('#',2).last.start_with?(CoreFixedBindings::PREFIX)}
        @installed_core_methods.delete_if{|name,_|name.split('#',2).last.start_with?(CoreFixedBindings::PREFIX)}
        self
      end
    end
    module InitializationScalarParity
      def install_core(bytes)
        result=super
        {'RangeError'=>'StandardError','FloatDomainError'=>'RangeError','IndexError'=>'StandardError'}.each do |name,parent|
          @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
        end
        constants=(@classes.fetch('Float')['constants'] ||= {})
        %w[INFINITY NAN EPSILON MAX MIN RADIX MANT_DIG DIG MIN_EXP MAX_EXP MIN_10_EXP MAX_10_EXP].each do |name|
          constants[name] ||= string_core_value(Float.const_get(name))
        end
        object_constants=(@classes.fetch('Object')['constants'] ||= {})
        %w[Numeric Float FloatDomainError].each do |name|
          object_constants[name] ||= class_value(name) if @classes.key?(name)
        end
        result
      end
    end
    module InitializationIntrinsicLinker
      def install_core(bytes)
        super
        ids={};todo=Array(@installed_core_roots).dup
        until todo.empty?
          id=todo.pop;next if ids[id];ids[id]=true;todo.concat(@rite.records.fetch(id).fetch(:children))
        end
        owners=Hash.new{|h,k|h[k]=[]}
        @installed_core_methods.each{|name,id|owners[id] << name.split('#',2).first}
        @core_fixed_definitions.each_value{|d|owners[d['id']] << d['owner']}
        @core_intrinsic_linkage=CoreIntrinsicLinker.link!(@rite.records,ids:ids.keys,method_owners:owners,fixed_definitions:@core_fixed_definitions)
        self
      end
    end
  end
end
