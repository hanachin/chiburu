# frozen_string_literal: true
require_relative 'native_block_conversion'
module ChiburuPrototype
  module SavedNativeMethodDispatch
    DECLARATION_SHA256 = '3dc80b9ec7a23a541eb833413bb0a9a94001f9cc7fb2a17a74818f93cfa574ba'.freeze
    module_function
    def declaration = NativeReentryActivationContracts.dsl.fetch('saved_native_method_dispatch')
    def reviewed? = Digest::SHA256.hexdigest(JSON.generate(declaration)) == DECLARATION_SHA256
    def assess(audit:, compiler_context:, snapshot:)
      # The current source identity covers the descriptor codec, native-only
      # flag setter, vm_send lookup bypass and every Method consumer. The
      # block gate covers the normalized block before the nested native send;
      # arbitrary block conversion must not consume its native-only flag.
      base=NativeBlockConversion.assess(audit:audit,compiler_context:compiler_context,snapshot:snapshot)
      {'enabled'=>base['enabled']==true && reviewed?, 'runtime_gate'=>base,
       'declaration'=>declaration, 'selection_authorized'=>false}
    rescue StandardError
      {'enabled'=>false}
    end
    def native_only?(object)
      return false unless reviewed? && object.is_a?(Hash) && object['kind']=='Instance' &&
        %w[Method UnboundMethod].include?(object['class'])
      d=object['method_value']
      return false unless d.is_a?(Hash) && declaration.fetch('descriptor').all? { |k,v| d.key?(k) && d[k]==v }
      return false unless d['bound']==(object['class']=='Method')
      return false if object['class']=='UnboundMethod' && !d['receiver'].nil?
      true
    end
    def exclusively_native?(selector, producers)
      rows=producers.select { |p| Array(p['selectors']).include?(selector) }
      !rows.empty? && rows.all? { |p| p['dispatch_mode']=='native_only' }
    end
  end
end
