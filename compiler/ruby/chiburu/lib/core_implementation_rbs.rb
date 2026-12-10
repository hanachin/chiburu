# frozen_string_literal: true
require_relative 'inline_rbs_contracts'
require_relative 'ruby_reentry_contracts'
module ChiburuPrototype
  # Contracts belong to immutable implementation bodies, not public spellings.
  # Units with an override or an unsupported dependency are omitted separately.
  module CoreImplementationRbs
    STRUCT_PATH=File.expand_path('core/parity/struct.rb',__dir__).freeze
    DATA_PATH=File.expand_path('core/parity/data.rb',__dir__).freeze
    # Only reviewed normal-return contracts are admitted to the active catalog.
    # Other declarations remain inventory evidence until their dependencies close.
    ADMITTED={STRUCT_PATH=>['Struct#inspect'].freeze,DATA_PATH=>['Data#inspect'].freeze}.freeze
    Selection=Struct.new(:paths,:bindings,keyword_init:true)
    module_function
    def selection(snapshot,base:,authority:,mrbc:ENV['MRBC'])
      return Selection.new(paths:base,bindings:[].freeze).freeze unless
        base.equal?(RbsTypeContracts::BUILTIN_INLINE_PATHS) &&
        authority.instance_of?(RubyReentryContracts::Authority) && mrbc && File.executable?(mrbc)
      current=CoreSemanticUpgrade.current_core_snapshot(mrbc)
      bindings=ADMITTED.filter_map do |path,allowed|
        text=File.binread(path);declared=InlineRbsContracts.read(text)
        # Never import an extra unreviewed declaration merely because its file
        # also contains a reviewed method.
        next unless declared.keys.sort==allowed.sort
        valid=allowed.all? do |mapping|
          id=snapshot.fetch('methods',{}).fetch(mapping){snapshot.fetch('core_methods',{})[mapping]}
          canonical=current.fetch('core_methods',{})[mapping]
          id.is_a?(Integer) && canonical.is_a?(Integer) && authority.permits?(snapshot,id) &&
            CoreSemanticUpgrade.fingerprint(snapshot,id)==CoreSemanticUpgrade.fingerprint(current,canonical) &&
            CoreSemanticUpgrade.metadata_fingerprint(snapshot,id)==CoreSemanticUpgrade.metadata_fingerprint(current,canonical)
        end
        {'path'=>path,'sha256'=>Digest::SHA256.hexdigest(text),'mappings'=>allowed}.freeze if valid
      end.freeze
      Selection.new(paths:(base+bindings.map{|r|r['path']}).freeze,bindings:bindings).freeze
    rescue StandardError, SystemStackError
      Selection.new(paths:base,bindings:[].freeze).freeze
    end
    # Compatibility for callers which used the initial Struct-only projection.
    def paths(snapshot,base:,authority:,mrbc:ENV['MRBC'])
      chosen=selection(snapshot,base:base,authority:authority,mrbc:mrbc)
      chosen.bindings.any?{|b|b['path']==STRUCT_PATH} ? chosen.paths : base
    end
    def validate!(snapshot,selection:,authority:)
      return true if selection.bindings.empty?
      fresh=self.selection(snapshot,base:RbsTypeContracts::BUILTIN_INLINE_PATHS,authority:authority)
      valid=selection.bindings.all?{|binding|fresh.bindings.include?(binding)}
      raise Unsupported,'core implementation body/type binding changed; restart analysis' unless valid
      true
    end
  end
end
