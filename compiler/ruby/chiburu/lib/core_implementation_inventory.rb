# frozen_string_literal: true
require 'json'
require 'digest'
require 'set'
require 'rbs'
require_relative 'core_semantic_upgrade'
require_relative 'ruby_reentry_contracts'
require_relative 'generic_reachability'
module ChiburuPrototype
  # Exhaustive accounting, not deletion authority. Missing contracts stay open.
  # The inventory separates Ruby bodies, native callbacks and mutable storage.
  module CoreImplementationInventory
    VERSION='core-implementation-inventory-v1'.freeze
    module_function
    def source_paths
      root=File.join(__dir__,'core')
      CoreLibrarySource::BASE.map{|n|File.join(root,n)}+
        CoreLibrarySource::PARITY.map{|n|File.join(root,'parity',n)}.select{|p|File.file?(p)}
    end
    def digest(path) = Digest::SHA256.file(path).hexdigest
    def dependencies
      %w[core_implementation_inventory.rb core_intrinsic_linker.rb core_library_source.rb core_operations.rb core_fixed_bindings.rb core_semantic_upgrade.rb ruby_reentry_contracts.rb ruby_reentry_contracts.json ../../capture/core_installation.rb core_operations_runtime_ir.rb].map{|n|File.join(__dir__,n)}+FixedCoreCallFrames.source_paths
    end
    def standard_signatures
      root=File.expand_path('../reference-source/rbs-3.10.0/core',__dir__)
      methods={};aliases=[];sources=[]
      read=lambda do |decl,scope|
        if decl.is_a?(RBS::AST::Declarations::Class) || decl.is_a?(RBS::AST::Declarations::Module)
          name=decl.name.to_s
          owner=name.start_with?('::') ? name.delete_prefix('::') : (scope+[name]).join('::')
          decl.members.each do |m|
            if m.is_a?(RBS::AST::Members::MethodDefinition)
              key="#{m.kind==:singleton ? 'SingletonClass:' : ''}#{owner}##{m.name}"
              (methods[key]||=[]).concat(m.overloads.map{|o|o.method_type.to_s})
            elsif m.is_a?(RBS::AST::Members::Alias)
              prefix="#{m.kind==:singleton ? 'SingletonClass:' : ''}#{owner}#"
              aliases << [prefix+m.new_name.to_s,prefix+m.old_name.to_s]
            else
              read.call(m,owner.split('::')) if m.is_a?(RBS::AST::Declarations::Class) || m.is_a?(RBS::AST::Declarations::Module)
            end
          end
        end
      end
      Dir.glob(File.join(root,'**','*.rbs')).sort.each do |path|
        RBS::Parser.parse_signature(File.binread(path)).last.each{|decl|read.call(decl,[])}
        sources << {'path'=>path,'sha256'=>digest(path)}
      end
      aliases.length.times do
        changed=false
        aliases.each do |key,original|
          if !methods.key?(key) && methods.key?(original)
            methods[key]=methods[original].dup;changed=true
          end
        end
        break unless changed
      end
      {'methods'=>methods,'sources'=>sources,'authority'=>'signature candidates only; no normal-return or dispatch authority'}
    end
    def analyze(snapshot,authority:nil)
      current=CoreSemanticUpgrade.current_core_snapshot(ENV.fetch('MRBC'))
      records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
      canonical_ids=CoreSemanticUpgrade.core_record_closure(snapshot).keys.to_set
      body_names=snapshot.fetch('core_methods',{}).group_by{|_,id|id}.transform_values{|rows|rows.map(&:first).sort}
      runtime_ids=Set.new;pending=(snapshot.fetch('core_methods',{}).values+snapshot.fetch('core_fixed_definitions',{}).values.map{|d|d['id']}).dup
      until pending.empty?
        id=pending.pop;next unless runtime_ids.add?(id)
        pending.concat(records.fetch(id).fetch('children',[]))
      end
      calls=[];accesses=[];implicit=[]
      control_boundaries=%w[SUPER CALL HASH HASHADD HASHCAT RESCUE CLASS MODULE EXEC DEF TDEF SDEF METHOD LAMBDA SCLASS TCLASS ALIAS UNDEF]
      canonical_ids.sort.each do |id|
        r=records.fetch(id)
        r.fetch('instructions').each do |ins|
          op=ins['op'];args=ins['args'];base={'irep'=>id,'pc'=>ins['pc'],'op'=>op,
            'mappings'=>body_names[id]||[],'phase'=>runtime_ids.include?(id) ? 'runtime' : 'initialization'}
          if GenericReachability::SENDS.include?(op)
            name=r.fetch('symbols')[args[1]]
            row=base.merge('selector'=>name,'binding'=>'unclassified','authority'=>false)
            if ins['core_operation']
              result=RubyReentryContracts.for_instruction(snapshot:snapshot,record_id:id,
                instruction_index:r['instructions'].index(ins),authority:authority)
              row.merge!('binding'=>result.known? ? 'sealed_intrinsic' : 'unverified_intrinsic',
                'operation'=>ins['core_operation'],'callbacks'=>result.callback_selectors,'authority'=>result.known?)
            elsif (target=ins['core_fixed'])
              canonical=current.fetch('core_fixed_definitions',{})[target['name']]
              verified=canonical && target['owner']==canonical['owner'] && records.key?(target['id']) &&
                CoreSemanticUpgrade.fingerprint(snapshot,target['id'])==CoreSemanticUpgrade.fingerprint(current,canonical['id']) &&
                CoreSemanticUpgrade.metadata_fingerprint(snapshot,target['id'])==CoreSemanticUpgrade.metadata_fingerprint(current,canonical['id'])
              row.merge!('binding'=>verified ? 'sealed_fixed_body' : 'unverified_fixed_body','target'=>target,'authority'=>!!verified)
            end
            calls << row
          elsif (names=GenericReachability::IMPLICIT[op])
            implicit << base.merge('selectors'=>Array(names),'binding'=>op=='BLKCALL' ? 'possible_block_callback' : 'implicit_runtime_boundary_unreviewed')
          elsif control_boundaries.include?(op)
            implicit << base.merge('selectors'=>[],'binding'=>'runtime_control_or_native_boundary_unreviewed')
          end
          if %w[GETIV SETIV GETGV GETSV SETGV GETCV SETCV GETCONST GETMCNST SETCONST SETMCNST].include?(op)
            accesses << base.merge('name'=>r.fetch('symbols')[args[1]],'binding'=>'shared_storage_unreviewed')
          end
        end
      end
      signatures=standard_signatures
      declarations=source_paths.to_h{|p|[p,InlineRbsContracts.read(File.binread(p))]}
      typed=signatures['methods'].merge(declarations.values.reduce({}){|m,d|m.merge(d.transform_values{|v|v.map(&:to_s)})})
      mappings=snapshot.fetch('core_methods',{}).sort.map do |mapping,id|
        {'mapping'=>mapping,'irep'=>id,'signature_candidates'=>typed[mapping]||[],
          'body_sha256'=>CoreSemanticUpgrade.fingerprint(snapshot,id),
          'metadata_sha256'=>CoreSemanticUpgrade.metadata_fingerprint(snapshot,id)}
      end
      gaps=calls.select{|r|r['phase']=='runtime' && !r['authority']}+
        implicit.select{|r|r['phase']=='runtime'}+accesses.select{|r|r['phase']=='runtime'}
      {'version'=>VERSION,'scope'=>'all installed compiler-owned Ruby core records; generated backend Ruby and Host facade require separate certification',
       'deletion_authority'=>false,'complete'=>gaps.empty?,
       'composition_sha256'=>Digest::SHA256.hexdigest(CoreLibrarySource.source),
       'input_sha256'=>Digest::SHA256.hexdigest(JSON.generate(CoreSemanticUpgrade.canonical(snapshot))),
       'compiler_dependencies'=>dependencies.map{|p|{'path'=>p,'sha256'=>digest(p)}},
       'toolchain'=>{'path'=>File.realpath(ENV.fetch('MRBC')),'sha256'=>digest(File.realpath(ENV.fetch('MRBC')))},
       'sources'=>source_paths.map{|p|{'path'=>p,'sha256'=>digest(p)}},'rbs_sources'=>signatures['sources'],
       'definitions'=>mappings,'calls'=>calls,'implicit_calls'=>implicit,'accesses'=>accesses,
       'summary'=>{'source_files'=>source_paths.length,'core_ireps'=>canonical_ids.size,'public_mappings'=>mappings.size,
         'explicit_calls'=>calls.size,'binding_counts'=>calls.group_by{|r|r['binding']}.transform_values(&:size),
         'runtime_explicit_calls'=>calls.count{|r|r['phase']=='runtime'},'implicit_calls'=>implicit.size,
         'storage_accesses'=>accesses.size,'runtime_open_boundaries'=>gaps.size,
         'mappings_with_signature_candidates'=>mappings.count{|r|!r['signature_candidates'].empty?}}}
    end
    def validate_sources!(report,snapshot:nil)
      (report.fetch('sources')+report.fetch('rbs_sources')+report.fetch('compiler_dependencies')+[report.fetch('toolchain')]).each do |row|
        raise Unsupported,"core module source changed: #{row['path']}" unless digest(row['path'])==row['sha256']
      end
      raise Unsupported,'core source composition changed' unless
        Digest::SHA256.hexdigest(CoreLibrarySource.source)==report['composition_sha256']
      if snapshot
        actual=Digest::SHA256.hexdigest(JSON.generate(CoreSemanticUpgrade.canonical(snapshot)))
        raise Unsupported,'core module input changed' unless actual==report['input_sha256']
      end
      true
    end
  end
end
