# frozen_string_literal: true
require_relative '../capture/closed_entry_frontier'
require_relative '../capture/saved_entry_receiver'
require_relative '../capture/generator_preparation'
require_relative '../capture/analysis_adapters'
require_relative '../capture/core_build_artifact'
require_relative '../chiburu/lib/ruby_reentry_contracts'
require_relative 'boundary_body_fingerprint'
require_relative 'closed_rack_method_closure'
module ChiburuWIT
 # A deliberately bounded boundary summary: the application may only execute
 # ClosedEntryEffectSlice's data-returning exact-self graph. The inspected WIT
 # wrapper creates plain data, Input and Errors, invokes that graph once, and
 # iterates its data response. Request data is never an executable descriptor.
 # Unknown application effects, changed builtin dispatch, or changed wrapper
 # implementation fall back to the full structural retention proof.
 module ClosedRackFrontier
  C=ChiburuPrototype
  POLICY_PATH=File.join(__dir__,'closed_rack_boundary.json').freeze
  # Include physical block/iterator and error types conservatively, as well as
  # all ancestor methods. No method-name guess removes a callback on these types.
  DATA_CLASSES=%w[String Array Hash Integer Float Symbol NilClass TrueClass FalseClass Class Module Proc Enumerator Exception].freeze
  module_function
  def reject!(reason) = raise(Unsupported,reason)
  class Unsupported < StandardError; end
  def analyze(snapshot, reason_dump: nil)
   C::RubyIR::CoreFingerprintFacts.within{analyze_with_fingerprint_facts(snapshot,reason_dump:reason_dump)}
  end
  def analyze_with_fingerprint_facts(snapshot, reason_dump: nil)
   validate_binding!
   policy=JSON.parse(File.read(POLICY_PATH))
   reject!('unrecognized boundary summary') unless policy['schema']=='closed-rack-data-domain-v1'
   policy.fetch('sources').each do |name,hash|
    reject!('boundary source changed: '+name) unless Digest::SHA256.file(File.join(__dir__,name)).hexdigest==hash
   end
   objects=snapshot.fetch('objects').to_h{|o|[o.fetch('id'),o]}
   reject!('ambiguous object identities') unless objects.size==snapshot.fetch('objects').size
   classes=snapshot.fetch('classes');ids=classes.values.map{|r|r.fetch('id')}
   reject!('ambiguous class identities') unless ids.uniq.size==ids.size
   root=objects.fetch(snapshot.fetch('root_app_id'))
   reject!('not the plain WIT Rack wrapper') unless root['kind']=='Instance' && root['class']=='Host::Rack::Application' && !root.key?('singleton_class')
   reject!('unsupported pending autoload') unless Array(snapshot.dig('source_loader','autoloads')).empty?
   methods=snapshot.fetch('methods');core_methods=snapshot.fetch('core_methods')
   application_methods=methods.reject{|key,id|core_methods[key]==id}
   aliases=snapshot.fetch('method_native_aliases',{})
   roots=[]
   policy.fetch('methods').each do |key,row|
    id=methods.fetch(key)
    body_matches=C::CoreSemanticUpgrade.fingerprint(snapshot,id)==row.fetch('body') || BoundaryBodyFingerprint.matches?(snapshot,id,key,POLICY_PATH)
    reject!('boundary method changed: '+key) unless body_matches && C::CoreSemanticUpgrade.metadata_fingerprint(snapshot,id)==row.fetch('metadata') &&
      snapshot.fetch('method_visibility',{}).fetch(key,'public')==(key.end_with?('#initialize') ? 'private' : 'public') && !aliases.key?(key)
    roots<<id
   end
   flow=C::ConstructorReceiverFlow.allocate;flow.instance_variable_set(:@classes,classes)
   ancestors=->(name){flow.send(:constant_ancestors,name) || reject!('unknown ancestry: '+name)}
   %w[Host::Rack::Application Host::Rack::Input Host::Rack::Errors Host::Rack::ApplicationCodec].each do |name|
    reject!('changed wrapper ancestry') unless ancestors.call(name)==[name,'Object','Kernel']
    if name!='Host::Rack::ApplicationCodec'
     reject!('singleton wrapper constructor or dispatch') if classes.fetch(name).key?('singleton_class')
    end
    reject!('altered wrapper dispatch metadata') if %w[undefined_methods removed_native_methods prepends].any?{|k|Array(classes.fetch(name)[k]).any?}
   end
   reject!('unexpected Errors initializer') if methods.key?('Host::Rack::Errors#initialize') || aliases.key?('Host::Rack::Errors#initialize')
   reject!('extra wrapper self dispatch') if application_methods.keys.any?{|k|k.start_with?('Host::Rack::Application#') && !%w[Host::Rack::Application#call Host::Rack::Application#initialize].include?(k)}
   codec_owner=classes.fetch('Host::Rack::ApplicationCodec').fetch('singleton_class')
   reject!('changed codec singleton owner') unless codec_owner=='SingletonClass:Host::Rack::ApplicationCodec'
   reject!('extra codec singleton dispatch') unless methods.keys.select{|k|k.split('#',2).first==codec_owner}.sort==policy.fetch('methods').keys.select{|k|k.split('#',2).first==codec_owner}.sort
   codec_row=classes.fetch(codec_owner)
   reject!('changed codec dispatch') if %w[includes prepends undefined_methods removed_native_methods].any?{|k|Array(codec_row[k]).any?} || aliases.keys.any?{|k|k.split('#',2).first==codec_owner}
   # Guard lexical lookup as well as physical object classes. The wrapper's
   # GETCONST operations must still name the source-reviewed declarations.
   wanted=%w[String Array Hash Integer ArgumentError TypeError RangeError].to_h{|n|[n,['Object',n]]}
   wanted.merge!({'ApplicationCodec'=>['Host::Rack','Host::Rack::ApplicationCodec'],'Input'=>['Host::Rack','Host::Rack::Input'],'Errors'=>['Host::Rack','Host::Rack::Errors']})
   wanted.each do |name,(scope,target)|
    ref=classes.fetch(scope).fetch('constants').fetch(name)
    reject!('changed boundary constant '+name) unless ref.is_a?(Hash) && objects.dig(ref['ref'],'kind')=='ClassRef' && objects.dig(ref['ref'],'name')==target
    %w[Host Host::Rack Host::Rack::Application Host::Rack::Input Host::Rack::Errors Host::Rack::ApplicationCodec].each do |nested|
     next if nested==scope
     reject!('shadowed boundary constant '+name) if classes.fetch(nested).fetch('constants',{}).key?(name)
    end
   end
   # Hash/String/Array values accepted by the application proof must not carry
   # singleton dispatch that the wrapper's data operations could invoke.
   reject!('singleton dispatch on saved primitive data') if objects.values.any?{|o|%w[String Array Hash].include?(o['kind']) && (o.key?('singleton_class') || (o.key?('class') && o['class']!=o['kind']))}
   program=C::RubyIR::Program.new(snapshot)
   receiver=C::RubyIR::SavedEntryReceiver.analyze(program)
   reject!('unresolved saved application receiver') unless receiver['supported']
   app_program=program.revise(snapshot_changes:{'root_app_id'=>receiver.fetch('receiver_object')})
   app=C::RubyIR::ClosedEntryFrontier.analyze(app_program)
   reject!('application effects not closed: '+app['reason'].to_s) unless app['supported']
   # This application domain rejects SETIV, reflection, calls on env/foreign
   # receivers, callbacks, and definitions. The reviewed wrapper does not write
   # @app after initialization or pass its own receiver to application code.
   current=canonical_core
   current_flow=C::ConstructorReceiverFlow.allocate;current_classes=current.fetch('classes').transform_values(&:dup)
   # The standard GeneratorPreparation makes Class a Module subclass. Compare
   # against that same source-owned backend normalization, not the raw capture.
   current_classes.fetch('Class')['super']=current_classes.fetch('Module').fetch('id')
   current_flow.instance_variable_set(:@classes,current_classes)
   owners=DATA_CLASSES.flat_map do |name|
    chain=ancestors.call(name)
    reject!('changed builtin ancestry: '+name) unless chain==current_flow.send(:constant_ancestors,name)
    chain
   end.uniq
   # Exceptions may be instantiated on rejected WIT inputs. Preserve their
   # actual error hierarchy, including an overridden error method if present.
   classes.each_key{|name|owners.concat(ancestors.call(name)) if classes[name]['builtin'] && ancestors.call(name).include?('Exception')}
   owners.uniq!
   owners.each do |name|
    row=classes.fetch(name)
    reject!('altered builtin dispatch metadata: '+name) if %w[undefined_methods removed_native_methods prepends].any?{|k|Array(row[k]).any?}
    reject!('application override on boundary data: '+name) if application_methods.keys.any?{|key|key.split('#',2).first==name} || aliases.keys.any?{|key|key.split('#',2).first==name}
   end
   owners.each do |name|
    singleton=classes.fetch(name)['singleton_class']
    next unless singleton
    reject!('changed builtin singleton ancestry') unless current_classes[name] && current_classes[name]['singleton_class']==singleton && ancestors.call(singleton)==current_flow.send(:constant_ancestors,singleton)
    reject!('application singleton override on boundary type') if application_methods.keys.any?{|k|k.split('#',2).first==singleton} || aliases.keys.any?{|k|k.split('#',2).first==singleton}
    reject!('altered builtin singleton metadata') if %w[undefined_methods removed_native_methods prepends].any?{|k|Array(classes.fetch(singleton)[k]).any?}
   end
   authority=C::RubyReentryContracts.authenticate_current_core_snapshot(snapshot)
   reject!('unavailable current-core body authority') unless authority
   core=snapshot.fetch('core_methods').select{|key,id|owners.include?(key.split('#',2).first)}
   reject!('changed core boundary implementation') unless core.values.all?{|id|authority.permits?(snapshot,id)}
   roots.concat(core.values).concat(app.fetch('retained_ireps'))
   roots.concat(snapshot.fetch('native_enum_step_definitions',{}).values)
   helpers=snapshot.fetch('core_fixed_definitions',{}).values.map{|r|r.fetch('id')}
   reject!('unbound fixed helper') unless helpers.all?{|id|authority.permits?(snapshot,id)}
   roots.concat(helpers)
   records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]};keep=Set.new;queue=roots.uniq
   until queue.empty?
    id=queue.pop;next if keep.include?(id);keep<<id;queue.concat(records.fetch(id).fetch('children'))
   end
   base_retained=keep.to_a.sort
   method_roots=policy.fetch('methods').keys.map{|key|methods.fetch(key)}+
    app.fetch('executed_ireps')
   # Fixed helpers remain in the authenticated candidate universe. Their
   # actual direct call edges, including recursive/transitive calls, select
   # executable bodies in ClosedRackMethodClosure.
   # native_enum_step_definitions are lookup-identity markers for the native
   # fast path, not unconditional calls. Preserve the table and base universe;
   # the checked producer union below retains every possible target method.
   # __array_enum_step itself is still covered by the native callback seeds.
   iteration_receivers=ClosedRackCallReceivers.checked_sites(snapshot)
   method_closure=ClosedRackMethodClosure.analyze(snapshot,universe:base_retained,roots:method_roots,canonical_core:current,core_scopes:owners,
    iteration_receivers:iteration_receivers,reason_dump:reason_dump)
   if method_closure['supported']
    keep=method_closure.fetch('retained_ireps').to_set
    roots=method_closure.fetch('roots')
   end
   validate_binding!
   {'supported'=>true,'retained_ireps'=>keep.to_a.sort,'candidate_removed_ireps'=>records.keys.sort-keep.to_a,
    'roots'=>roots.uniq.sort,'complete'=>true,'receiver'=>receiver,'application'=>app,
    'boundary_summary'=>'source-reviewed data-only WIT Rack wrapper plus closed application effects',
    'retained_type_owners'=>owners.sort,'retained_core_mappings'=>core.select{|key,id|keep.include?(id)}.keys.sort,
    'method_closure'=>method_closure,'all_boundary_retained_count'=>base_retained.size,
    'all_boundary_core_mapping_count'=>core.size,
    'core_authority'=>authority.provenance,'policy_sha256'=>Digest::SHA256.file(POLICY_PATH).hexdigest,
    'snapshot_sha256'=>program.digest,'source_sha256'=>source_binding,'reuse_policy'=>'fresh application proof per snapshot; canonical core reference may be reused',
    'deletion_authority'=>false}
  rescue Unsupported,KeyError,TypeError,ArgumentError => error
   {'supported'=>false,'reason'=>error.message,'deletion_authority'=>false}
  end
  def canonical_core
   # Canonical core capture has its own IR input. It must not inherit the
   # application's AnalysisSession: its adapters would bind linker records to
   # the wrong Program and suppress intrinsic linking in the reference image.
   previous=Thread.current[C::RubyIR::AnalysisSession::SLOT]
   Thread.current[C::RubyIR::AnalysisSession::SLOT]=nil
   C::CoreSemanticUpgrade.current_core_snapshot(ENV.fetch('MRBC'))
  ensure
   Thread.current[C::RubyIR::AnalysisSession::SLOT]=previous
  end
  def source_binding
   paths=Dir[File.expand_path('../capture/*.rb',__dir__)]+[__FILE__,POLICY_PATH,BoundaryBodyFingerprint::POLICY_PATH,File.join(__dir__,'boundary_body_fingerprint.rb')]
   paths+=ClosedRackMethodClosure.source_binding.keys
   paths.uniq.sort.to_h{|path|[path,Digest::SHA256.file(path).hexdigest]}
  end
  def binding
   ([self,C::ClosedEntryEffectSlice,C::ConstructorReceiverFlow,C::RubyIR::ClosedEntryFrontier,C::RubyIR::ClosedEntryFrontier::Graph,C::RubyIR::DependencyGraph,C::RubyReentryContracts,C::RubyReentryContracts::Authority,C::CoreSemanticUpgrade,C::ClosureValues::PositionalEntry,C::RubyIR,C::RubyIR::Program,C::RubyIR::SavedEntryReceiver,C::RubyIR::GeneratorPreparation,C::RubyIR::CoreUpdate]+C::RubyIR::CoreFingerprintFacts.binding.grep(Module)+C::RubyIR::CoreBuildArtifact.binding.grep(Module)).uniq.map do |mod|
    [mod,(mod.instance_methods(false)+mod.private_instance_methods(false)).uniq.sort.map{|n|mod.instance_method(n)},mod.singleton_methods(false).sort.map{|n|mod.method(n)}]
   end + [[BoundaryBodyFingerprint,BoundaryBodyFingerprint.singleton_methods(false).sort.map{|name|BoundaryBodyFingerprint.method(name)},BoundaryBodyFingerprint::SOURCE_NAMES,BoundaryBodyFingerprint::POLICY_PATH],[DATA_CLASSES,POLICY_PATH],C::RubyIR::CoreFingerprintFacts.binding,C::RubyIR::CoreBuildArtifact.binding,ClosedRackMethodClosure.binding]
  end
  def validate_binding!
   reject!('analysis implementation changed') unless binding==BINDING && C::ClosedEntryEffectSlice::RECORD_KEYS.equal?(RECORD_KEYS_BINDING)
  end
  RECORD_KEYS_BINDING=C::ClosedEntryEffectSlice::RECORD_KEYS
  BINDING=binding.freeze
 end
end
