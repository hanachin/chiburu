# frozen_string_literal: true
require_relative 'program'
require_relative 'core_update'
require_relative 'pack_preparation'
module ChiburuPrototype
  module RubyIR
    # Target-independent runtime vocabulary, core import and class completion.
    # Only edited paths are copied. No private mutable generator snapshot exists.
    class GeneratorPreparation
      attr_reader :program, :saved_ids, :saved_methods, :symbol_classes,
                  :application_ids, :core_array_equal_irep, :array_enum_step_targets,
                  :native, :mutex, :saved_native_proc
      def self.apply(program, core_semantic_upgraded: false)
        new(program, core_semantic_upgraded: core_semantic_upgraded)
      end
      def initialize(program, core_semantic_upgraded:)
        raise ArgumentError, 'Program required' unless program.instance_of?(Program)
        snapshot=program.snapshot.merge('classes'=>program.snapshot.fetch('classes').transform_values(&:dup),
          'ireps'=>program.snapshot.fetch('ireps').dup, 'methods'=>program.snapshot.fetch('methods').dup)
        snapshot['ireps'][0]=snapshot['ireps'][0].merge('children'=>snapshot['ireps'][0].fetch('children',[]).dup)
      snapshot['ireps'][0]['symbols'] |= (1..9).map{|i|'$'+i.to_s}
      snapshot['ireps'][0]['symbols'] |= %w[__chiburu_backref_set __chiburu_backref_get __group __pre_match __post_match __last_group $~ $& $` $' $+]
      classes=snapshot.fetch('classes')
      %w[Module Method UnboundMethod].each do |name|
        classes[name] ||= {'id'=>classes.values.map{|c|c['id']}.max+1,'super'=>classes.fetch('Object')['id'],'builtin'=>true,'module'=>false}
      end
      classes['Class']['super']=classes['Module']['id']
      snapshot['ireps'][0]['symbols'] |= snapshot['objects'].select{|o|o['kind']=='Array'}.flat_map{|o|o.fetch('ivars',{}).keys}
      snapshot['ireps'][0]['symbols'] |= %w[method_missing const_missing initialize __ENCODING__ respond_to_missing? initialize_copy initialize_dup initialize_clone inherited included prepended extended method_added method_removed method_undefined singleton_method_added method public_method singleton_method instance_method call [] === owner receiver name arity parameters bind bind_call unbind source_location eql? == req opt rest keyreq key keyrest block raise fail class_variable_defined? class_variable_get class_variable_set class_variables remove_class_variable] + snapshot['ireps'].flat_map{|r|r.fetch('local_names',[]).compact}
      snapshot['ireps'][0]['symbols'] |= VmScalarParity::NAMES
      classes=snapshot.fetch('classes')
      %w[Numeric Float RangeError FloatDomainError].each do |name|
        next if classes.key?(name)
        parent=case name; when 'Float' then 'Numeric'; when 'FloatDomainError' then 'RangeError'; when 'RangeError' then 'StandardError'; else 'Object'; end
        classes[name]={'id'=>classes.values.map{|c|c['id']}.max+1,'super'=>classes.fetch(parent,classes.fetch('Object'))['id'],'builtin'=>true}
      end

        @application_ids=snapshot['ireps'].map{|r|r['id']}.freeze
        @native=snapshot.fetch('objects').any?{|o|%w[NativeProc Enumerator].include?(o['kind'])} || snapshot.fetch('ireps').any?{|r|(r.fetch('symbols') & (NativeValues::ENUM_METHODS+%w[to_proc])).any?}
        @mutex=snapshot.fetch('objects').any?{|o|o['kind']=='Mutex'}
        @saved_native_proc=snapshot.fetch('objects').any?{|o|o['kind']=='NativeProc'}
        # Compatibility producers return new values; commit their changes to IR.
        if ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1' && !core_semantic_upgraded
          program=CoreUpdate.apply(program.update_snapshot(snapshot))
          snapshot=program.snapshot.merge('classes'=>program.snapshot.fetch('classes').transform_values(&:dup),
            'ireps'=>program.snapshot.fetch('ireps').dup,'methods'=>program.snapshot.fetch('methods').dup)
          snapshot['ireps'][0]=snapshot['ireps'][0].merge('children'=>snapshot['ireps'][0].fetch('children',[]).dup)
        end
        snapshot=PackPreparation.apply(snapshot)
        @saved_ids=snapshot.fetch('ireps').map{|record|record.fetch('id')}.to_set.freeze
        @saved_methods=snapshot.fetch('methods').keys.to_set.freeze
        @snapshot=snapshot
        install_core_library!
        install_core_mappings!
        normalize_legacy_snapshot!
        @symbol_classes=@snapshot.fetch('classes').keys.freeze
      %w[Symbol NilClass TrueClass FalseClass Exception StandardError ScriptError SyntaxError LoadError NotImplementedError NameError RuntimeError ArgumentError NoMethodError TypeError ThreadError LocalJumpError FrozenError IndexError KeyError UncaughtThrowError RangeError ZeroDivisionError StopIteration NoMatchingPatternError Proc Enumerator Mutex].each do |name|
        next if @snapshot['classes'][name]
        @snapshot['classes'][name]={'id'=>@snapshot['classes'].values.map{|c|c['id']}.max+1,'super'=>@snapshot['classes'].dig(%w[Symbol NilClass TrueClass FalseClass Exception Proc Enumerator].include?(name) ? 'Object' : name=='StandardError' ? 'Exception' : 'StandardError','id'),'builtin'=>true}
      end
      @snapshot['classes']['KeyError']['super']=@snapshot['classes']['IndexError']['id'] if @snapshot['classes']['KeyError']['builtin']
      {'ScriptError'=>'Exception','SyntaxError'=>'ScriptError','LoadError'=>'ScriptError','NotImplementedError'=>'ScriptError','NameError'=>'StandardError','NoMethodError'=>'NameError','UncaughtThrowError'=>'ArgumentError','NoMatchingPatternError'=>'StandardError'}.each{|name,parent|@snapshot['classes'][name]['super']=@snapshot['classes'][parent]['id'] if @snapshot['classes'][name]['builtin']}
      @snapshot['classes']['ThreadError']['super']=@snapshot['classes']['StandardError']['id'] if @snapshot['classes']['ThreadError']['builtin']
      @snapshot['classes']['Mutex']['super']=@snapshot['classes']['Object']['id'] if @snapshot['classes']['Mutex']['builtin']
      %w[Array Hash].each do |name|
        @snapshot['classes'][name]['id']=@snapshot['classes'].values.map{|c|c['id']}.max+1 if @snapshot['classes'][name]['id']==0
      end

        @snapshot['classes']['Range'] ||= {'id'=>@snapshot['classes'].values.map{|c|c['id']}.max+1,'super'=>1,'builtin'=>true}
        @program=program.update_snapshot(@snapshot)
        @array_enum_step_targets=RubyIR.copy(@array_enum_step_targets) if @array_enum_step_targets
        remove_instance_variable(:@snapshot)
        freeze
      end
      private
      def install_core_library!
      core=@snapshot.delete('core_library')
      return unless core
      offset=@snapshot.fetch('ireps').length
      records=core.fetch('ireps').map(&:dup)
      records.each do |r|
        r['id']+=offset
        r['children']=r.fetch('children',[]).map{|id|id+offset}
      end
      # Link the imported initialization scope; existing child indices stay intact.
      @snapshot['ireps'][0]['children'] << offset
      @snapshot['ireps'].concat(records)
      @array_enum_step_targets={}
      @snapshot['native_enum_step_definitions']={}
      core.fetch('methods').each do |name,id|
        next unless name.start_with?('Array#','Range#','Hash#','String#')
        @core_array_equal_irep=id+offset if name=='Array#==' && !@snapshot['methods'].key?(name)
        if name.start_with?('Array#','String#') && !@snapshot['methods'].key?(name)
          @array_enum_step_targets[name.split('#',2).last]=id+offset
          @snapshot['native_enum_step_definitions'][name]=id+offset if NativeValues::ENUM_STEP_METHODS.include?(name.split('#',2).last)
        end
        @snapshot['methods'][name] ||= id+offset
      end
    end
      def install_core_mappings!
      @array_enum_step_targets ||= {}
      @snapshot['native_enum_step_definitions'] = @snapshot.fetch('native_enum_step_definitions',{}).dup
      @snapshot.fetch('core_methods',{}).each do |name,id|
        next if @snapshot['methods'].key?(name)
        @core_array_equal_irep=id if name=='Array#=='
        if name.start_with?('Array#','String#')
          selector=name.split('#',2).last
          @array_enum_step_targets[selector]=id
          @snapshot['native_enum_step_definitions'][name]=id if NativeValues::ENUM_STEP_METHODS.include?(selector)
        end
        @snapshot['methods'][name]=id
      end
      end
      def normalize_legacy_snapshot!
      return unless @snapshot['schema_version']==2
      @snapshot.merge!('schema_version'=>4,'object_graph_codec'=>ObjectGraph::VERSION,'object_graph_contract'=>ObjectGraph.contract,'symbols'=>[],'shapes'=>[])
      shapes={}
      @snapshot['objects']=@snapshot['objects'].map(&:dup)
      @snapshot['objects'].each do |object|
        object['frozen']=false unless object.key?('frozen')
        if object['kind']=='Instance'
          slots=object.fetch('ivars').keys.sort
          id=shapes[slots] ||= shapes.length+1
          object['shape_id']=id
        elsif object['kind']=='Hash'
          {'default'=>nil,'default_proc'=>nil,'default_mode'=>'value','compare_by_identity'=>false}.each{|k,v|object[k]=v unless object.key?(k)}
        end
      end
      @snapshot['shapes']=shapes.map{|slots,id|{'id'=>id,'ivars'=>slots}}
    end
    end
  end
end
