# frozen_string_literal: true

require_relative 'native_runtime_edge_audit'
require_relative 'callable_scope_semantic_pins'

module ChiburuPrototype
  # A selector-retention effect declaration for the VM's native Closure-only
  # eval/exec wrappers. This is candidate analysis only: it neither selects a
  # lookup winner nor grants method/body deletion authority.
  module NativeEvalWrapperEffects
    VERSION = 'native-eval-wrapper-effects-v144'.freeze
    WRAPPERS = %w[class_eval module_eval class_exec module_exec instance_eval instance_exec].freeze

    INTRINSIC_EFFECTS = {
      'method_table'=>'no method row is installed by the wrapper itself',
      'owner_default_visibility'=>'temporarily set to public and restored after closure execution',
      'visibility_scope'=>'temporarily replaced and restored after closure execution',
      'target_and_lexical_class'=>'temporarily replaced and restored after closure execution',
      'closure_body'=>'arbitrary Ruby effects remain in ordinary body reachability; no body effect is suppressed',
      'string_source'=>'not compiled or executed; non-Closure block returns an argument error',
      'control'=>'break status is normalized; other returned statuses pass through after context restoration',
      'heap_and_external_effects'=>'not claimed pure or effect-free'
    }.freeze

    module_function

    def wrapper?(selector)
      WRAPPERS.include?(selector.to_s)
    rescue StandardError
      false
    end

    # The result is a fresh, fail-closed assessment over the in-process audit
    # object and current compiler/source state. No report flag supplied by a
    # caller can authorize this classification on its own.
    def assess(selector:, audit:, audit_validation:, compiler_context:, snapshot:,
               semantic_pins:, root_obligations:, receiver_context:, classref_context:)
      selector = selector.to_s
      return denied(selector, 'selector is not one of the six reviewed wrappers') unless wrapper?(selector)

      current_pins = CallableScopeSemanticPins.verify(generator: compiler_context)
      audit_is_result = defined?(NativeRuntimeEdgeAudit::Result) &&
        audit.instance_of?(NativeRuntimeEdgeAudit::Result)
      audit_current = audit_is_result && compiler_context && snapshot &&
        audit.entry_contract == 'host_call_json_env' &&
        audit.validate_for_compiler_context(generator: compiler_context,
          snapshot: snapshot, emitted_wat: audit.emitted_wat) == true
      conditions = {
        'actual_native_runtime_audit_result'=>audit_is_result == true,
        'audit_validation_matches_current_context'=>audit_validation.is_a?(Hash) &&
          audit_validation['validated_for_compiler_context'] == true && audit_current == true,
        'host_call_json_env_entry_contract'=>audit_current == true &&
          audit.entry_contract == 'host_call_json_env',
        'native_callsite_coverage_complete'=>audit_current == true && audit.coverage_complete? == true,
        'callable_semantic_pins_current'=>current_pins.is_a?(Hash) &&
          current_pins['supported'] == true && semantic_pins.is_a?(Hash) &&
          semantic_pins['supported'] == true &&
          current_pins['pin_set_sha256'] == semantic_pins['pin_set_sha256'],
        'full_saved_callable_and_child_roots'=>root_obligations.is_a?(Hash) &&
          root_obligations['complete'] == true &&
          root_obligations['candidate_checks'].is_a?(Hash) &&
          root_obligations['candidate_checks'].values.all? { |value| value == true },
        'receiver_lookup_graph_complete'=>receiver_context.respond_to?(:metadata_complete?) &&
          receiver_context.metadata_complete? == true,
        'classref_lookup_graph_complete'=>classref_context.respond_to?(:metadata_complete?) &&
          classref_context.metadata_complete? == true
      }
      unresolved = conditions.filter_map { |name, passed| name unless passed }
      {
        'version'=>VERSION,
        'selector'=>selector,
        'status'=>unresolved.empty? ? 'SOURCE_BOUND_CLOSURE_WRAPPER_CANDIDATE' : 'WRAPPER_EFFECT_GATE_DENIED',
        'authorized_for_candidate_classification'=>unresolved.empty?,
        'conditions'=>conditions,
        'unresolved'=>unresolved,
        'current_pin_set_sha256'=>current_pins.is_a?(Hash) ? current_pins['pin_set_sha256'] : nil,
        'native_audit_wat_sha256'=>audit_is_result ? audit.wat_sha256 : nil,
        'intrinsic_effects'=>INTRINSIC_EFFECTS,
        'preservation_policy'=>[
          'every saved Closure, Method/UnboundMethod value, method closure, fixed helper, native enumerator helper, and validated child IREP remains rooted',
          'closure child self is TOP; no block receiver or lexical owner narrowing is applied',
          'instance_* may create empty singleton-class nodes; complete saved lookup graphs enumerate every start node and unknown owners remain retained, so missing singleton metadata is fail-open',
          'ordinary override, missing-selector, native callback, and native re-entry edges remain active',
          'method/alias/visibility/include/constant mutation in any reachable body or opcode still widens normally',
          'exception handlers, ensure targets, return/break/raise paths remain subject to existing callable-body control closure'
        ],
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'effect_proof'=>false
      }
    rescue StandardError, SystemStackError => error
      denied(selector, "wrapper effect gate failed closed: #{error.class}")
    end

    def denied(selector, reason)
      {
        'version'=>VERSION,
        'selector'=>selector.to_s,
        'status'=>'WRAPPER_EFFECT_GATE_DENIED',
        'authorized_for_candidate_classification'=>false,
        'conditions'=>{},
        'unresolved'=>[reason],
        'intrinsic_effects'=>INTRINSIC_EFFECTS,
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'effect_proof'=>false
      }
    end
    private_class_method :denied
  end
end
