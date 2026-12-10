# frozen_string_literal: true

require 'digest'
require 'json'
require 'set'
require_relative 'callable_body_closure'
require_relative 'receiver_dispatch_context'
require_relative 'constructor_receiver_flow'
require_relative 'generic_reachability'
require_relative 'callable_scope_semantic_pins'
require_relative '../source-loader/standard_core_rbs_normal_returns'

module ChiburuPrototype
  # Intraprocedural candidate provenance for a direct, source-proven native
  # Object#clone call. A successful ordinary-instance clone preserves its
  # class ancestry; this pass does not model effects or exception values.
  # Results are dispatch candidates only and never authorize selection or
  # mapping deletion.
  class NativeCloneReceiverFlow
    VERSION = 'native-clone-receiver-flow-v144'.freeze
    SENDS = GenericReachability::SENDS.freeze
    WORLD_MUTATION_OPS = GenericReachability::MUTABLE_WORLD.freeze
    WORLD_MUTATION_SELECTORS = (
      ConstructorReceiverFlow::WORLD_MUTATION_SELECTORS + %w[
        attr define_singleton_method singleton_class
      ]
    ).uniq.freeze
    MAX_ITERATIONS = 20_000
    CLONE_CALLBACKS = %w[initialize_clone initialize_copy].freeze
    SOURCE_MARKERS = {
      'wat_generic_instance_alloc' => '(call $vm_instance (call $vm_class (local.get $self)))',
      'wat_same_class_copy' => '(i32.store offset=8 (i32.wrap_i64 (local.get $v)) (i32.load offset=8 (i32.wrap_i64 (local.get $self))))',
      'wat_clone_singleton_copy' => '(if (local.get $clone) (then (call $vm_object_copy_singleton (local.get $self) (local.get $v))))',
      'wat_callback_exception_propagation' => '(if (local.get $s) (then (return (local.get $s) (local.get $ignored) (local.get $t))))',
      'wat_normal_copy_return' => '(i32.const 0) (local.get $v) (i64.const 0)',
      'ruby_generic_clone_route' => "(call $vm_object_copy (local.get $self) (i32.const #{'#{name==\'clone\' ? 1 : 0}'}) (local.get $parent))",
      'ruby_classref_clone_route' => '(call $vm_object_copy_class (local.get $self) (i32.const',
      'ruby_clone_hook_symbol' => "def object_copy_clone_symbol = @symbol_ids.fetch('initialize_clone')"
    }.freeze
    # Only the generic instance (kind 4) copy path is admitted by this pass.
    # Every source-defined special representation root must be present in the
    # class graph, and the exact representation emitters are pinned below.
    SPECIAL_REPRESENTATION_ROOTS = %w[
      Integer Symbol NilClass TrueClass FalseClass String Array Hash RuntimeError
      Exception Class Module Float Range Proc Enumerator Mutex Method UnboundMethod
    ].freeze
    # Helper-local reviewed source identities for representation emitters and
    # the native Kernel#clone definition inventory not covered by the common
    # semantic pin set. Markers below are useful checks, never source authority.
    HELPER_LOCAL_SOURCE_PINS = {
      'lib/app_collections.rb' => '1db0b1678ffe1cf4b3c19b14c091b0bcfb362ad540e44ec586e0606ac2d43a6b',
      'lib/app_instance_runtime.rb' => '5b0c448581ab3f0acaf8a05c685f27e89d3abf81795632ace2a6b4a0442846c1',
      'lib/app_keywords.rb' => '24ef5a316465f08dfe121f4fd223bbabc2cc723c012031926445ba0ca8529454',
      'lib/app_instance_runtime.folded-ir.json' => '98b86887b56b1aafe900df85269905d1a948bbffe35153df387df8485d0a4982',
      'lib/app_iteration_native_ir.rb' => 'f177a391d12b65079fd10f7177ce0210e52926ad4fcb251f45b455f745a18d6a',
      'lib/app_native_acceptance_runtime_ir.rb' => 'e6532ed355abd24e48f7d65a9df2650b02b184c954dd9f2a7a62cadb5d223d3c',
      'lib/app_singleton_runtime.folded-ir.json' => '82c87139c261e34d911da6916d59ae117b5e8e43ba613c54834e62287c316a99',
      'lib/cell_capture_runtime_ir.rb' => 'aabde5fa0d7bccbc3bcb121b144c107eca7f1fc2f2ba85de1477661e71db034f',
      'lib/core_operations_runtime_ir.rb' => '8c0ed32a2f1434f66a8cdd230c40f7cd442605f5f383f9906ea500a36f91fa1e',
      'lib/enumerator_continuation_runtime_ir.rb' => 'c86eb65b7da21d25bba91355ea693f3353c88cc115777da9a9361ddf0e763816',
      'lib/generic_builtins_ir.rb' => 'bb636ec9abf6cd40c2cf9fd13d044865c74e4b713ac91682ce22e13f5f5d15c7',
      'lib/generic_runtime_ir.rb' => 'ef05068de580d7890d833664eac781e538eb056f2709cf6b207eb52c9e7ff31b',
      'lib/generic_runtime_native_ir.rb' => '75c84b39952c5820a338d7d9cd081d04b9bfd66eb9568d9797a48a9c1d9f0154',
      'lib/graph_hash_set.folded-ir.json' => '9221c1efdb84da289c1be22508edfeba4359b64282aabb55dab38ded2bf0d421',
      'lib/host_codec_native_ir.rb' => 'c6ce185ee6d9c5e0b455996d711e2e3a88001c6d04ae4503d99d73ebc0dba7f2',
      'lib/lexical_super_native_ir.rb' => '4bad4ddf38e03cafc9ea526222b09fc15a4ba85cc7a288824e5a1a4087a99f5e',
      'lib/native_callback_continuation_builtins_ir.rb' => 'aaffb266266d7ac4f24f314494645e0a412db4f708b34eeeb593d8fe8ba7dc08',
      'lib/native_collection_runtime_ir.rb' => '2c5b84e5c1f9bee738083f1b1c1852250e0c27093567e521ffa556b1c3faa26c',
      'lib/native_folded_recipe_ir.rb' => '90719cb21a951b82bb069efadc59e5e912830cd7ad73c1e57d21ecd76614aa3b',
      'lib/native_instruction_tree_adapter.rb' => '617a8d1884191d3bcac70386352d3477656f008863d648bfbc8a57517f5ab1ce',
      'lib/native_ir/folded/app_iteration_runtime.json' => '3991e7efbab3f516ca710be52e28a1fe4dad3f2fa1eaed269278bccf472bdcc9',
      'lib/native_ir/folded/array_initialize_aot_runtime.json' => '99d1e7e121763b7f20e31bc1b939273e005862dfa7bfe1b40353a6d4b7c059d8',
      'lib/native_ir/folded/base64_kernel.json' => 'e00fb0c97ccb8d6c324755c7a1434408a3efab615312081c2cf2b265c1bef634',
      'lib/native_ir/folded/binary_float_kernel.json' => 'bab4434f420447c378d8f42c0c3a71e386a047955076965d6830d1003de2c6df',
      'lib/native_ir/folded/binary_integer_kernel.json' => 'c0ca8fc957efa25a7767b6a598e8dd9f523bbb6fdc085dd6a68dddecf2221828',
      'lib/native_ir/folded/core_operations_runtime.json' => 'ab111a340a65fedc2e35d039035d43e35869c1efe0e3e194538c50efb503533e',
      'lib/native_ir/folded/float_text_runtime.json' => '25f7b07526622e28eb1d4abbabc94db683e354ed92679f7ab7257993ae5d985d',
      'lib/native_ir/folded/generic_app_call.json' => 'c7f5416a430926e26b2d70376a43bc55a8eb76887c5232461bec78947f671c8a',
      'lib/native_ir/folded/generic_array_value.json' => 'ce8084f1f2c405383a1e9ecc1fb6dcb288cac63cb4c64c22e4f49314bd0a1c0d',
      'lib/native_ir/folded/generic_runtime_core.json' => 'ce160a703dee678f46e695f9f7651eb5d7a66b797ea17a518bed744491d138c7',
      'lib/native_ir/folded/generic_runtime_execution.json' => '6bebbed96d08be6f3c9ed1d6df51af82095eaf72634707f8b829f08f3f560358',
      'lib/native_ir/folded/generic_runtime_symbol_helpers.json' => '2a9bf1e621e3b5bbbf2129954b1ba715c46f5ca6cf46e859152ad3b33a3c7128',
      'lib/native_ir/folded/generic_runtime_vm_send.json' => '25fad81a2507ec464db8640e97cd1e6c0bb917675bec09f155c5aaa9b50fc8ab',
      'lib/native_ir/folded/native_value_runtime.json' => '8cfd61c7af03f7a98575176d1cbf3e3c7c976db0123f3684276c7f0412e80516',
      'lib/native_ir/folded/object_shell_saved.json' => '64c1fdd2c857e55a06229e9ff9ad53a603cb499f7bfe78ff9fcda464825ed987',
      'lib/native_ir/folded/vm_base64_codec.json' => 'acabef74d22cbbd967267a9607b1f82d3905a71e3bc49d465eb7d61491af6bf1',
      'lib/native_ir/folded/vm_collection_parity.json' => 'aad3e80902e919cc780b28ce91f6cb9bb0d68a60870d688680fbb08779795cc1',
      'lib/native_ir/folded/vm_entry_ext.json' => 'dafd72ebaafcdf03cd08fe60ed91c7654af5c89c00c9dacd4ba6dfd3fbb76691',
      'lib/native_ir/folded/vm_enumerator_parity.json' => '133ba2c48aa9030841863b196194110e7b55d451a70acdf50d602796501b9b4a',
      'lib/native_ir/folded/vm_format_decimal.json' => 'd570208826e4acf098ff590b5b1c09ffcdbdae405f09bbd11793bfa8064cbf77',
      'lib/native_ir/folded/vm_integer_codec.json' => 'bf21acc4cb27a3a747332ddcdbe3b40b9836e86acf6540201f6130696b6bae1d',
      'lib/native_ir/folded/vm_scalar_parity.json' => '86ae013a5c52eb3862c746ab90affd914855b90b1240bf48808a369a8b36a511',
      'lib/native_ir/generic_runtime_shell.wat' => '1dfe8437ab8a384d24acc57c8c0e403ca8fd111d4b6ede1d26c175d10ab8847b',
      'lib/native_ir/host_codec_entry.json' => 'f45e351cedac183f9ae5821461d4a8cf626c61ee812dae49d6a18ee6961fcfe6',
      'lib/native_ir/object_builtin_recipes.json' => 'a9d46f10ec7b36ca793aaa7ab03f930d7fd65e740749e4079df2c5eb5a36ab81',
      'lib/native_ir/string_numeric/app_scalar_runtime.json' => 'd520a6ee210055f06e25d6ca507a7eebee11cb223937ccae6cc3ed529481145e',
      'lib/native_ir/string_numeric/arithmetic_runtime.json' => 'df341d77c14720fed1c5cc89c565186afed0bc5838f10e2a8dfbd6d3f999b573',
      'lib/native_ir/string_numeric/base64_kernel.json' => '3e41daf56a2292d14fc272501f9e65d7028eb8fa219a054d4a0c50e35a20271c',
      'lib/native_ir/string_numeric/binary_float_kernel.json' => '9219bf6f8b9c96fc87adbe1ef400fff99fb8ca46029ceaac6236d7c1a4dcb90f',
      'lib/native_ir/string_numeric/binary_integer_kernel.json' => '147c38941a3b784414044935486b090e1276f489e4ab8e19efca6f51f1b1400e',
      'lib/native_ir/string_numeric/core_api_v46.json' => '8f98113b6959dc8d5fcfe645a59e0259141769467f3eb66d854a6a5c54fac422',
      'lib/native_ir/string_numeric/float_text_runtime.json' => 'a06a1c809ca4bb381c9244f00cfaf6558a15e7b17ddb9e4bd69e6ce1e87808c1',
      'lib/native_ir/string_numeric/folded_base64_aot_adapters.json' => '0e17cc921ab493fd43ad255adb85de7dac572022e7730de7fd6b4367bd2e3764',
      'lib/native_ir/string_numeric/folded_binary_float_aot_adapters.json' => '682423b660804146b259b559e329dbef9aa2eba9ee5a8cbe646219272404afe1',
      'lib/native_ir/string_numeric/folded_binary_integer_aot_adapters.json' => '1beec4e521cadb77efd76e4794a54bc155eedc04a070426bee465ccfb83bbc3d',
      'lib/native_ir/string_numeric/folded_core_api_v46.json' => '90965f1491beee126ecdda29d5221f19a7f3991cb29bd283f54e67d7e818b545',
      'lib/native_ir/string_numeric/folded_float_text_runtime.json' => '25f7b07526622e28eb1d4abbabc94db683e354ed92679f7ab7257993ae5d985d',
      'lib/native_ir/string_numeric/folded_string_case_runtime.json' => 'cd3e1ed05e75b790c31c795af879ec6569945e715286a351bafe606aae53e178',
      'lib/native_ir/string_numeric/folded_string_encode_runtime.json' => 'e66293d2d2969a6e15bce2bc69fdfa1e7d182b2b10acce3792da3d4d4635646c',
      'lib/native_ir/string_numeric/folded_string_runtime.json' => '0699c6655404b09273c41b7606b75800ce45a92fa236710421d542d5a47f8181',
      'lib/native_ir/string_numeric/folded_string_split_aot.json' => '533792b56a51211a89c1d7465e27809f8b2f7364f392989cd532a49dbb3c3bb8',
      'lib/native_ir/string_numeric/folded_string_web_aot.json' => '5e3cf005b72ce397cc2b6fe0efa27eddec641b2130be9fdf6e69810d846fe6e5',
      'lib/native_ir/string_numeric/integer_chr_encoding.json' => 'e78c6e003b813da93cb8db80d3061f8f1ba24cd88e68f4a95e36befd45dca91d',
      'lib/native_ir/string_numeric/string_case_runtime.json' => '65264b142f5b0746ed5de5a0bd52e71d1348b553b9898fae84400126022f8bb1',
      'lib/native_ir/string_numeric/string_runtime.json' => '43eff079563e852e62c5cc1b6ec298252062e4337bc72b8c74df84d6b11ef239',
      'lib/native_ir/string_numeric/string_split_aot.json' => '970adf698781895b8d4dc0a6abdcc33b462d1e85fac72ec6ecf9cd1e7f4754ee',
      'lib/native_ir/string_numeric/string_web_aot.json' => '9326749f17e1ecd911226b81e1bd3309fc2fff1f0582e04f7d81d4b967a537a0',
      'lib/native_ir/string_numeric/vm_base64_codec.json' => '3f94d1e8f3d9d1b2dee969666f9a002b01ab8b03c6d9b20d29387aaafa28cb40',
      'lib/native_ir/string_numeric/vm_format_decimal.json' => 'c3f0cf9df4f628805829db3c1b7fe9f51608902bf4d7eb4f6ec39d3df973f22f',
      'lib/native_ir/string_numeric/vm_integer_codec.json' => 'fbb5147ebcfc8dc4461c37b6792804a0e54b01c9419bf70e148c5001babd765e',
      'lib/native_ir/string_numeric/vm_scalar_parity.json' => '36b83ac1121727d5281a5037e0fa860b510e0d0c5b85bbb319376e8f6da3ed21',
      'lib/native_static_runtime_ir.rb' => 'afc19c23bb106d2480a9a6ec8bcbec6047687483b6498d9618fea700cce095d4',
      'lib/native_template_ir.rb' => 'a37e48e8508992910f47d8ff5ed8bfe5c76bc29594f0f6561b5e1d35a15ec813',
      'lib/native_templates/collections/array_equality_aot.json' => 'ff2d85b4384e4bffc8ffab90f027c51ff50643664d99f49babdab2377f6c5f44',
      'lib/native_templates/collections/array_join_aot.json' => 'c16662eaa796eb21430fceac7bb04619e51cf1eba6e03f84d92562343593d306',
      'lib/native_templates/collections/folded/app_collections_runtime.json' => '91642a1285e04a8d4ae64260dd036a46c03e1bd868bca00e6cd51a022b8b76fd',
      'lib/native_templates/collections/folded/array_callback_constructors.json' => 'b972267d2c2e8fac4a492fb326d72bf2fa173d4a743518097ed64f096e724667',
      'lib/native_templates/collections/folded/array_completion_runtime.json' => 'b79a51cd34ea77c63745ff1bad91bb7df2aa3f68d2a254b40813ce18da1ac2b2',
      'lib/native_templates/collections/folded/array_equality_aot.json' => 'fb91d47cf7ad7940660eff750d999c1dfbfc6c576b34c6c99e0a334526c64f54',
      'lib/native_templates/collections/folded/array_join_aot.json' => 'de246de54c874607c9f067eef96089c7b2d50b81d4efdc9214c926c2b257d012',
      'lib/native_templates/collections/folded/generic_hash_runtime.json' => '27b43790c1e9f9f47ab9065e44d7cd9be7b7f243503bcb8bb4572c7b00dbaa56',
      'lib/native_templates/collections/folded/hash_access_runtime.json' => '39a252f3bf0c55d0f932f7fef3e4df4d511264793362f42f77d3129c1eef38bb',
      'lib/native_templates/collections/folded/hash_api_runtime.json' => '3463728fc42169b65df362136b1aaa04d141c10c3bd0c537bcb607a6c567497e',
      'lib/native_templates/collections/folded/hash_core_storage.json' => '169df8a45aa01259e8350520573c3a20dcdd9b3b7b708d6f0a9bd987ebd5217f',
      'lib/native_templates/collections/folded/hash_equal_runtime.json' => 'b607d7f5ed54876815a55df2d5ff4ecae8019e6ae4816aad5935cdc819471937',
      'lib/native_templates/collections/folded/hash_format_runtime.json' => '2dcda715779b9460516b4c03361057839e6ff78ef8526df17ff04800fb103a49',
      'lib/native_templates/collections/folded/hash_iteration_runtime.json' => '32ceb588a6a09573ad490026ae444797c2597783f29ad7ad155d87eee1f5480e',
      'lib/native_templates/collections/folded/hash_key_runtime.json' => '54cd3430c397f6956d74ec173705520c87b590785975218cd8b6751f276816a4',
      'lib/native_templates/collections/hash_api_runtime.json' => '18d1d9b3929e8e83afdbbbf01b1e9d2f8a4b0ca44a44406c159f76b16dac9bae',
      'lib/native_templates/collections/hash_core_storage.json' => 'da8922798138be4955f24b0540d9f83665a63e5d6000b3cdbf390ec2cc6218cb',
      'lib/native_templates/collections/hash_format_runtime.json' => 'fbbb684e073922f59f009889172092abcaad9b0c9d33e71cdb8d92856a9641de',
      'lib/native_templates/collections/hash_iteration_runtime.json' => '3d1312401abebae730c6dfa20f186a23c52f262b3996051e109c7b187c8a51f2',
      'lib/native_templates/collections/hash_key_runtime.json' => 'ac2cb5149d5aca5aa5110189f026606707bc3094f2dc831565e453073b4cf70a',
      'lib/native_templates/core/app_call_wrapper.json' => '7e50665532da734478cafa6839e9b2f11c771ab908c1b86f6cc41c2e515d08dc',
      'lib/native_templates/core/value_runtime_v3.json' => 'f3df036fe5272cfd274b1b510804a86ff30c7996eb8c2e3e5160f2e6a2d24866',
      'lib/native_templates/core/value_runtime_v4.json' => 'eac9e4b5efc44d1efb4fb39ba1b9f4c5e3def8b86cddd6d0d76d0fa57a05698a',
      'lib/native_value_builtins_ir.rb' => '5e45b1324127141efd39e2f78f7a253de82fe7a31c06327d8249e6361e3eb845',
      'lib/native_value_runtime_ir.rb' => '446a1ed0fdd54ccca9b69194049fa7ee492f9ee74c82e641f3331bcdf02e8ff2',
      'lib/native_value_templates_ir.rb' => 'a6b7745583e6e3c4a973159d65805f33fbb3da6c82d4106df47c187dd42aac22',
      'lib/native_value_vm_send_ir.rb' => 'b507631074675b14f5896f92188d5fd561c6e23695cdffcc3d5fedd636413717',
      'lib/object_builtin_native_ir.rb' => '1d2efd616affbf39a8e12ff48819cdbf83908b68c20921daa32e0829eb770f1d',
      'lib/object_native_ir.rb' => '30e1f4fcbf280582434359eebf02b4c2b2f5b18385c13650da289af6056f59a2',
      'lib/object_reflection_native_ir.rb' => 'fae5802b52f7557d89594d0391bf653f1d368271ab4d3a45266946e21f4e8d45',
      'lib/object_shell_native_ir.rb' => '029e56c13ec6d08031b3c21b0a4caa94b1a3a618d19f90caeed4109716894b4f',
      'lib/object_vm_send_ir.rb' => 'c1e43faca283d57859c2755a1d55ec4cbb4de68b4e48a22f1fbb71b294dfcc37',
      'lib/proc_closure_runtime_ir.rb' => 'e0220602b2a9bb4ab225b06a43c69221d163cc213524e3c606ca5e2e25375ca4',
      'lib/proc_return_control_ir.rb' => '28a736eaa13c09fbe6562f0c5f572eea16f4843b73c0aa9649a35b825056f9cc',
      'lib/return_control_ir.rb' => 'ce647288cf381b1db05be5bfcc732510f300b3c423bd457cb7db32be99868640',
      'lib/string_numeric_native_ir.rb' => '82b7c0dde1dddb5112dfe0d63aaff648b7c212b6f2ff17657774327ec0697aeb',
      'lib/string_runtime_builtins_ir.rb' => '96d89917d1d017dc7670aad3c29e1b2637615caa4d58b6c21cb83a97a16a0d33',
      'lib/vcall_wrapper.folded-ir.json' => 'd6781d0cf4fac65d3845f46469abe6c5e8b1761f72ea7ddff9f16dce2073b13b',
      'lib/vm_collection_parity_ir.rb' => '77d5aa24ac77e52166bcb4486e2addc551659ed112df75861a683b5853db99ac',
      'lib/vm_execution_builtins_ir.rb' => '2a35f8fdf354f78e6ef9550b29f6a41ed5a230018eccfe3957c672589b57598b',
      'lib/vm_execution_native_ir.rb' => 'f5a1b5a4007f65e02ebbf659d194a2626d3c28148c2efca8521eddfa50e2633a',
      'lib/vm_object_parity.folded-ir.json' => '076745137fd42dc6c2f0b83a86138482e8006a4bc5626bc1fceb9ba388be33d5',
      'lib/vm_object_parity.native-ir.json' => 'd18c5df2b2898798c2fdbfcbec49d219efd43daa2d44ae1e4630efd7d51aff39',
      'lib/vm_regexp_builtins_ir.rb' => '697aa147b83f36d94e1d4b44ae5a95cd41c25a490d5bf155f34911264e3b7563',
      'lib/vm_scalar_parity_native_ir.rb' => '3677b52240263a8576843900a17ef09016ab6de70c1c19daa84a90ce6ca16601',
      'lib/vm_time_parity_ir.rb' => 'a82a840a2dbf8bf2537ac16908261cc13165113e7308ccd1305100ed6413d9c7',
      'lib/wat_app_call_wrapper_ir.rb' => 'b54f7f3066c447ea837a2d9c426cddc3a89421e99397c8bb890fc7e8f7efb808',
      'lib/wat_base_runtime_ir.rb' => '4579516c96c408ee475ee19c38d6d6d5f988092aa4eb99d83eb0178c96fba135',
      'lib/native_ir/native_function_signatures.json' => '4809f9c47ea42cbe8da771c8534102425aa0060e9ec33ee9baf07e9665642086',
      'lib/module_assembly_ir.rb' => '2f5e5579adffe5872b307208b1d0e2bb3221b58288e158ff5529963d56326109',
      'lib/native_ir/module_global_bridge.json' => 'e3b76c128dd10ed6183c3fd2352414ec032a20ec83a09c24a68fd5296c51d4ed',
      'lib/host_entry_assembly_ir.rb' => '9adee6feb005fd4ef58ec66fa074ba5ab7ec7a92b01879698ca6e8945625f7ff',
      'lib/assembly_pruner_ir.rb' => '8fc2c79c4c7521adc710e045aa6629e2c6456ff77ce5e2d9a044707e9800df30',
      'lib/vm_module_assembly_ir.rb' => 'ea2dad450dd7b9d61199e4854eaa1127e540c2fe49debc5eb4efd7a7bc424451',
      'lib/sparse_data_ir.rb' => '9ed7be58936926b0fa882700c04403bb057746d29949d44085c6a3d883fff588',
      'lib/sparse_data_segments.rb' => '130f25319cc0cc941995e62365100ff03a310581909c47e44a79237c46e06beb',
      'lib/i32_constant_fold_ir.rb' => '9b128e55bbde7cbf6adc5ee93e4abde3086149eeb3dbc2bfbd9c271008613473',
      'lib/function_analysis_ir.rb' => 'a4515a1c836b14d2cbd72a6f453ae369dc39b5b3d5b8734f89b127bef9a6ba1a',
      'lib/runtime_section_emission.rb' => '7de43d115ad6b5b19dc023a1eefdd41f435e69c5c3f4b1171075058e6ff52ec5',
      'lib/runtime_main_plan.rb' => '7abb969c036c24845d5e0a7a2d6b5ecc3e272b7418075ae98657ed70ad5d99f4',
      'lib/continuation_site_effects_ir.rb' => 'd3459a6dffd3ffe71406ddf59de80900d7f99bb38c8754240b08c4aa204b1a09',
      'lib/irep_continuation_placement_ir.rb' => '16b622f768bedaec6581bf4d0030ec9f1d1ba7080d38042b04955e53b792fea4',
      'lib/runtime_field_section.rb' => 'd5b40aa1b5cbc6176ead16a1edf4757156a4529184673ae2d11e1f6166625ff1',
      'lib/assembly_render_session.rb' => '2400c5c48d9770d92a83ccc2b0c0721f8aa648797ef8f8573192cf051ced83a9',
      'lib/full_direct_assembly_audit_ir.rb' => 'c245c3ae1b96d03f620e804afff9bdde24dedad236cdbce4f1481618b7c17dd6',
      'lib/aot_body_compatibility_report.rb' => '56cccb01c8dcf288efa1a9fc4e8d9c959b7820e59383211c86bebb9c85a67b20',
      'lib/app_scalar_runtime.rb' => '9c993e70809c6479e645b75ba33b0378632d0d6eb0945c6103537dcb78be36e6',
      'lib/array_completion_runtime.wat' => 'c0b0c9776233df37c87c3802899cd417445274ca07d4f08e83e4ad8fdc811531',
      'lib/array_dynamic_fill.rb' => 'e5082bbc787f36e0e53c10e4115031c22eaa1499bf43f77f81b69018991b21db',
      'lib/array_join_aot.wat' => '3005b28c84bacae18b5d6ef7eb10bbae9fdfb8ca3442b662e41d3c0c7b4b213e',
      'lib/array_initialize_conversion.rb' => '64f12fa2ea6fe85898055c52b7e763a28f65a20a9372d1da766083a7b53c954c',
      'lib/array_runtime_lowering.rb' => 'be8d8b7de4c77617f94b3075d07560c5b7153afe7154b0cd024dedab025ed566',
      'lib/arithmetic_lowering.rb' => '21875c3c09666e4666ce8f1c0f18bfcec3cac4772e012f42a8da83efde25b817',
      'lib/binary_float_aot.rb' => 'e310e6d8eb4a6400ba2c8dc1125868b3ed73d770e34bb592618f6754359b6ae3',
      'lib/cell_capture.rb' => '7386f97ccc1402bc07ab40734043f294ec068498b32e1982b49145a442a48e0f',
      'lib/core_operations_runtime.rb' => '9658e098bb9ffb8996516711f408e2292d0411b47e9f2420df52e863ed3c48b6',
      'lib/generic_hash_runtime.wat' => '736c5d67b83e78b5290740f31217ce1428e2ea5c0c761296b01986fac16c51ba',
      'lib/hash_error_lowering.rb' => 'b1bf46a62ff9aebbb0e0b54ff119629d9e14ca2ab70953045438f411f653f3b7',
      'lib/guest_core_definitions.rb' => '1c58c6ccd19eef77edb528c029615843c226b18658febe8757cf01de708f8716',
      'lib/proc_closure.rb' => '579214ae7a4d48a24e887670ad3f9da95d84892c9a217ed2f64f78840a65909d',
      'lib/string_runtime.wat' => '92e524156edb3b458b849601a385a675b3c8e027a2f41d2071e720246ffc0589',
      'lib/splat_coercion.rb' => '693439bb1579145d731613961c1f52eff08402572e17e811af555790524d2a4f',
      'lib/vm_exception_ext.wat' => '5e317967e1dff9908c03b9acb54fe10cbee0a5adc676534a42a1432f280c3a64',
      'lib/vm_scalar_parity.wat' => 'f570cdea0a75088c25b9e33c0259d1cf5023d25c88dff411ae9c44274657293d'
    }.sort.to_h.freeze
    HELPER_LOCAL_SOURCE_PIN_SET_SHA256 = Digest::SHA256.hexdigest(JSON.generate(HELPER_LOCAL_SOURCE_PINS)).freeze
    # Reviewed active extension chains for the real execution_compiler profile.
    # GenericGenerator#generate does not call inherited prune_runtime, so that
    # unrelated chain is deliberately outside this bounded gate.
    ACTIVE_GENERATOR_METHOD_CHAIN_ROWS = {
      "generate" => [
        ["ChiburuPrototype::VmResources", "lib/vm_resources.rb", 11, "e6d0d79633ea86b5e0a44dab1ab0ebe60dbc7336497d6e51c4eedbd17a439f9d"],
        ["ChiburuPrototype::VmTimeParity", "lib/vm_time_parity.rb", 6, "a82167861e7691a4df726fad827af5d04f28c257046d320c40508fe751dfe81b"],
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 85, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"],
        ["ChiburuPrototype::GenericGenerator", "lib/generic_generator.rb", 821, "85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60"],
        ["ChiburuPrototype::WatGenerator", "lib/missing_method_aot.rb", 713, "c4dcfb68a04a39e28a4c5afa71830ef5001a93e03381885e847edd634776db58"]
      ],
      "runtime_template" => [
        ["ChiburuPrototype::VmRegexpParity", "lib/vm_regexp_parity.rb", 18, "435992858016e94f5502f35bb1db5455df876018f5b4d92cd74701718a570105"],
        ["ChiburuPrototype::VmObjectParity", "lib/vm_object_parity.rb", 595, "ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333"],
        ["ChiburuPrototype::VmScalarParity", "lib/vm_scalar_parity.rb", 23, "a274e6d5cda670510247439adc175a8e370e5fb1c808e4b405ed7ef689573db5"],
        ["ChiburuPrototype::VMCollectionParity", "lib/vm_collection_parity.rb", 61, "76e7b42e07c919a7c03e8a9960b169f69516082516c1c75acd3dc6a3c5b950ef"],
        ["ChiburuPrototype::VmExecutionExt", "lib/vm_execution_ext.rb", 18, "dd58a47379d31621e7a644bd92c15d018c9d88cbd3d40f9480c4b631eb7c33f5"],
        ["ChiburuPrototype::EnumeratorContinuation", "lib/enumerator_continuation.rb", 69, "e98c7ed0556a1dc40ee082604bfba81ece44acaa4bf4e7d1361d13199f5ec914"],
        ["ChiburuPrototype::StringRuntime", "lib/string_runtime.rb", 84, "ea975364fc2794e7f9eeae34f534b4547ef205b9bd4869b4bbdcba3f5f2def0c"],
        ["ChiburuPrototype::NativeValueRuntime", "lib/native_value_runtime.rb", 186, "2cadafdcb3dc5f2d3f9e5fbebda1d456e7d6f42d7df6393fb35f6a8dc64684c3"],
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 106, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"],
        ["ChiburuPrototype::GenericGenerator", "lib/generic_generator.rb", 1435, "85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60"]
      ],
      "builtins" => [
        ["ChiburuPrototype::VmRegexpParity", "lib/vm_regexp_parity.rb", 10, "435992858016e94f5502f35bb1db5455df876018f5b4d92cd74701718a570105"],
        ["ChiburuPrototype::VmTimeParity", "lib/vm_time_parity.rb", 10, "a82167861e7691a4df726fad827af5d04f28c257046d320c40508fe751dfe81b"],
        ["ChiburuPrototype::VmObjectParity", "lib/vm_object_parity.rb", 636, "ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333"],
        ["ChiburuPrototype::VmScalarParity", "lib/vm_scalar_parity.rb", 80, "a274e6d5cda670510247439adc175a8e370e5fb1c808e4b405ed7ef689573db5"],
        ["ChiburuPrototype::VMCollectionParity", "lib/vm_collection_parity.rb", 22, "76e7b42e07c919a7c03e8a9960b169f69516082516c1c75acd3dc6a3c5b950ef"],
        ["ChiburuPrototype::VmExecutionExt", "lib/vm_execution_ext.rb", 73, "dd58a47379d31621e7a644bd92c15d018c9d88cbd3d40f9480c4b631eb7c33f5"],
        ["ChiburuPrototype::ArrayInitializeConversion", "lib/array_initialize_conversion.rb", 152, "64f12fa2ea6fe85898055c52b7e763a28f65a20a9372d1da766083a7b53c954c"],
        ["ChiburuPrototype::NativeCallbackContinuation", "lib/native_callback_continuation.rb", 8, "60208bf385d11c1c0fb789d5a2dffe280862460506bee8582b6ae23d6e11d774"],
        ["ChiburuPrototype::StringRuntime", "lib/string_runtime.rb", 88, "ea975364fc2794e7f9eeae34f534b4547ef205b9bd4869b4bbdcba3f5f2def0c"],
        ["ChiburuPrototype::NativeValueRuntime", "lib/native_value_runtime.rb", 70, "2cadafdcb3dc5f2d3f9e5fbebda1d456e7d6f42d7df6393fb35f6a8dc64684c3"],
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 287, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"],
        ["ChiburuPrototype::GenericGenerator", "lib/generic_generator.rb", 1300, "85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60"]
      ],
      "generic_value_runtime_wat" => [
        ["ChiburuPrototype::VmResources", "lib/vm_resources.rb", 8, "e6d0d79633ea86b5e0a44dab1ab0ebe60dbc7336497d6e51c4eedbd17a439f9d"],
        ["ChiburuPrototype::VMCollectionParity", "lib/vm_collection_parity.rb", 40, "76e7b42e07c919a7c03e8a9960b169f69516082516c1c75acd3dc6a3c5b950ef"],
        ["ChiburuPrototype::CoreOperationsRuntime", "lib/core_operations_runtime_ir.rb", 29, "8c0ed32a2f1434f66a8cdd230c40f7cd442605f5f383f9906ea500a36f91fa1e"],
        ["ChiburuPrototype::NativeCallbackContinuation", "lib/native_callback_continuation.rb", 24, "60208bf385d11c1c0fb789d5a2dffe280862460506bee8582b6ae23d6e11d774"],
        ["ChiburuPrototype::EnumeratorContinuation", "lib/enumerator_continuation.rb", 92, "e98c7ed0556a1dc40ee082604bfba81ece44acaa4bf4e7d1361d13199f5ec914"],
        ["ChiburuPrototype::StringRuntime", "lib/string_runtime.rb", 25, "ea975364fc2794e7f9eeae34f534b4547ef205b9bd4869b4bbdcba3f5f2def0c"],
        ["ChiburuPrototype::NativeValueRuntime", "lib/native_value_runtime.rb", 23, "2cadafdcb3dc5f2d3f9e5fbebda1d456e7d6f42d7df6393fb35f6a8dc64684c3"],
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 283, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"],
        ["ChiburuPrototype::GenericGenerator", "lib/generic_generator.rb", 384, "85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60"]
      ],
      "generic_collection_runtime_wat" => [
        ["ChiburuPrototype::GenericGenerator", "lib/generic_generator.rb", 374, "85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60"]
      ],
      "app_collection_runtime_wat" => [
        ["ChiburuPrototype::WatGenerator", "lib/array_runtime_lowering.rb", 285, "be8d8b7de4c77617f94b3075d07560c5b7153afe7154b0cd024dedab025ed566"],
        ["ChiburuPrototype::AppCollections", "lib/app_collections.rb", 19, "1db0b1678ffe1cf4b3c19b14c091b0bcfb362ad540e44ec586e0606ac2d43a6b"]
      ],
      "app_scalar_runtime_wat" => [
        ["ChiburuPrototype::AppScalarRuntime", "lib/app_scalar_runtime.rb", 7, "9c993e70809c6479e645b75ba33b0378632d0d6eb0945c6103537dcb78be36e6"]
      ],
      "value_runtime_wat" => [
        ["ChiburuPrototype::GenericGenerator", "lib/generic_generator.rb", 1283, "85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60"],
        ["ChiburuPrototype::WatGenerator", "lib/arithmetic_lowering.rb", 147, "21875c3c09666e4666ce8f1c0f18bfcec3cac4772e012f42a8da83efde25b817"]
      ],
      "builtins_ir" => [
        ["ChiburuPrototype::ModuleIR::VmRegexpBuiltinsIR", "lib/vm_regexp_builtins_ir.rb", 11, "697aa147b83f36d94e1d4b44ae5a95cd41c25a490d5bf155f34911264e3b7563"],
        ["ChiburuPrototype::ModuleIR::VmTimeParityTypedBuiltins", "lib/vm_time_parity_ir.rb", 75, "a82a840a2dbf8bf2537ac16908261cc13165113e7308ccd1305100ed6413d9c7"],
        ["ChiburuPrototype::VmObjectParityNativeBuiltins", "lib/object_builtin_native_ir.rb", 91, "1d2efd616affbf39a8e12ff48819cdbf83908b68c20921daa32e0829eb770f1d"],
        ["ChiburuPrototype::VmScalarParityNativeIR", "lib/vm_scalar_parity_native_ir.rb", 29, "3677b52240263a8576843900a17ef09016ab6de70c1c19daa84a90ce6ca16601"],
        ["ChiburuPrototype::ModuleIR::VMCollectionParityTypedBuiltins", "lib/vm_collection_parity_ir.rb", 84, "77d5aa24ac77e52166bcb4486e2addc551659ed112df75861a683b5853db99ac"],
        ["ChiburuPrototype::ModuleIR::VmExecutionBuiltinsIR", "lib/vm_execution_builtins_ir.rb", 12, "2a35f8fdf354f78e6ef9550b29f6a41ed5a230018eccfe3957c672589b57598b"],
        ["ChiburuPrototype::ArrayInitializeConversion", "lib/array_initialize_conversion.rb", 7, "64f12fa2ea6fe85898055c52b7e763a28f65a20a9372d1da766083a7b53c954c"],
        ["ChiburuPrototype::NativeCallbackContinuationBuiltinsIR", "lib/native_callback_continuation_builtins_ir.rb", 7, "aaffb266266d7ac4f24f314494645e0a412db4f708b34eeeb593d8fe8ba7dc08"],
        ["ChiburuPrototype::StringRuntimeBuiltinsIR", "lib/string_runtime_builtins_ir.rb", 12, "96d89917d1d017dc7670aad3c29e1b2637615caa4d58b6c21cb83a97a16a0d33"],
        ["ChiburuPrototype::ModuleIR::NativeValueBuiltinsIR", "lib/native_value_builtins_ir.rb", 12, "5e45b1324127141efd39e2f78f7a253de82fe7a31c06327d8249e6361e3eb845"],
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 129, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"],
        ["ChiburuPrototype::GenericGeneratorBuiltinsIRFoldedAdapter", "lib/generic_builtins_ir.rb", 280, "bb636ec9abf6cd40c2cf9fd13d044865c74e4b713ac91682ce22e13f5f5d15c7"],
        ["ChiburuPrototype::ModuleIR::GenericGeneratorBuiltinsIR", "lib/generic_builtins_ir.rb", 13, "bb636ec9abf6cd40c2cf9fd13d044865c74e4b713ac91682ce22e13f5f5d15c7"]
      ],
      "builtins_nodes" => [
        ["ChiburuPrototype::ModuleIR::VmRegexpBuiltinsIR", "lib/vm_regexp_builtins_ir.rb", 43, "697aa147b83f36d94e1d4b44ae5a95cd41c25a490d5bf155f34911264e3b7563"],
        ["ChiburuPrototype::ModuleIR::VmExecutionBuiltinsIR", "lib/vm_execution_builtins_ir.rb", 66, "2a35f8fdf354f78e6ef9550b29f6a41ed5a230018eccfe3957c672589b57598b"],
        ["ChiburuPrototype::NativeCallbackContinuationBuiltinsIR", "lib/native_callback_continuation_builtins_ir.rb", 15, "aaffb266266d7ac4f24f314494645e0a412db4f708b34eeeb593d8fe8ba7dc08"],
        ["ChiburuPrototype::GenericGeneratorBuiltinsIRFoldedAdapter", "lib/generic_builtins_ir.rb", 286, "bb636ec9abf6cd40c2cf9fd13d044865c74e4b713ac91682ce22e13f5f5d15c7"],
        ["ChiburuPrototype::ModuleIR::GenericGeneratorBuiltinsIR", "lib/generic_builtins_ir.rb", 51, "bb636ec9abf6cd40c2cf9fd13d044865c74e4b713ac91682ce22e13f5f5d15c7"]
      ],
      "native_generic_vm_send" => [
        ["ChiburuPrototype::GenericGenerator", "lib/generic_runtime_native_ir.rb", 128, "75c84b39952c5820a338d7d9cd081d04b9bfd66eb9568d9797a48a9c1d9f0154"]
      ],
      "native_object_runtime_fields" => [
        ["ChiburuPrototype::VmObjectParity", "lib/vm_object_parity.rb", 812, "ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333"]
      ],
      "native_collection_runtime_fields" => [
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 337, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"]
      ],
      "native_float_text_fields" => [
        ["ChiburuPrototype::ArrayCompletionRuntime", "lib/array_completion_runtime.rb", 345, "1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881"]
      ]
    }.transform_values { |rows| rows.map(&:freeze).freeze }.freeze
    ACTIVE_GENERATOR_CHAIN_PATHS = ACTIVE_GENERATOR_METHOD_CHAIN_ROWS.values.flatten(1).map { |row| row[1] }.uniq.sort.freeze
    SPECIAL_KIND_SOURCE_MARKERS = {
      'lib/generic_runtime.wat' => [
        '(i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 1)) (then (return (i32.const {{string_class}})))',
        '(i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 2)) (then (return (i32.const {{array_class}})))',
        '(i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 3)) (then (return (i32.const {{hash_class}})))',
        '(i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 6)) (then (return (i32.const {{runtime_error_class}})))',
        '(i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 11)) (then (return (i32.const 2)))',
        '(i64.eq (i64.and (local.get $v) (i64.const 7)) (i64.const 1)) (then (return (i32.const {{integer_class}})))',
        '(call $init_header (local.get $p) (i32.const 10) (i32.const 72))'
      ],
      'lib/exception_runtime_ir.rb' => [
        "call('init_header',get(:p),i32(7),i32(40))",
        'store(get(:p),get(:class),8)'
      ],
      'lib/vm_scalar_parity.wat' => [
        '(call $init_header (local.get $p) (i32.const 12) (i32.const 8))'
      ],
      'lib/array_completion_runtime.wat' => [
        '(call $init_header (local.get $p) (i32.const 13) (i32.const 24))',
        '(call $init_header (local.get $p) (i32.const 1) (i32.add (i32.const 16) (local.get $n)))'
      ],
      'lib/array_join_aot.wat' => [
        '(call $init_header (local.get $out) (i32.const 1) (i32.add (i32.const 16) (i32.wrap_i64 (local.get $total))))'
      ],
      'lib/generic_hash_runtime.wat' => [
        '(call $init_header (local.get $p) (i32.const 3) (i32.const 40))'
      ],
      'lib/string_runtime.wat' => [
        '(call $init_header (local.get $p) (i32.const 1) (i32.const 16))'
      ],
      'lib/native_value_runtime.wat' => [
        '(call $init_header (local.get $p) (i32.const 14) (i32.const 16))',
        '(call $init_header (local.get $p) (i32.const 15) (i32.const 40))',
        '(call $init_header (local.get $p) (i32.const 17) (i32.const 0))'
      ],
      'lib/vm_object_parity.wat' => [
        '(call $init_header (local.get $p) (i32.const 20) (i32.const 32))'
      ],
      'lib/object_shell_native_ir.rb' => [
        "[['Symbol','symbol_class',3],['NilClass','nil_class',0],['TrueClass','true_class',6],['FalseClass','false_class',2]]",
        "left=name=='Symbol' ? n.call('i64_and',[],[value,n.call('i64_const',[7])]) : value",
        "condition=n.call('i64_eq',[],[left,n.call('i64_const',[tag])])"
      ],
      'lib/guest_core_definitions.rb' => [
        "'Kernel'=>%w[class eval caller caller_locations raise fail dup clone to_s inspect !~ === <=> hash respond_to? is_a? kind_of?]"
      ]
    }.freeze

    Fact = Struct.new(:bound, :reason, keyword_init: true) do
      def self.top(reason = nil) = new(bound: nil, reason: reason&.to_s&.freeze).freeze
      def self.owner(bound) = new(bound: bound, reason: nil).freeze
      def top? = !bound.is_a?(ReceiverDispatchContext::Bound)
      def owner? = !top?

      def join(other)
        return Fact.top('invalid receiver fact join') unless other.is_a?(Fact)
        return self if owner? && other.owner? && bound.signature == other.bound.signature
        Fact.top('receiver ancestry differs across paths')
      end

      def to_h
        {'state'=>owner? ? 'finite_lookup_ancestor' : 'top',
          'bound'=>owner? ? bound.to_h : nil, 'reason'=>reason}
      end
    end

    Result = Struct.new(:irep_id, :send_sites, :complete, :fallback_reason,
      :world_epoch, :callbacks_preserved, :normal_edge_only, keyword_init: true) do
      def complete? = complete == true

      def to_h
        {'version'=>NativeCloneReceiverFlow::VERSION, 'irep_id'=>irep_id,
          'send_sites'=>send_sites.map do |row|
            row.merge('receiver_fact'=>row.fetch('receiver_fact').to_h,
              'result_fact'=>row.fetch('result_fact').to_h)
          end,
          'complete'=>complete?, 'fallback_reason'=>fallback_reason,
          'world_epoch'=>world_epoch, 'callbacks_preserved'=>callbacks_preserved == true,
          'normal_edge_only'=>normal_edge_only == true,
          'retained_clone_callbacks'=>CLONE_CALLBACKS,
          'selection_authorized'=>false, 'retention_authorized'=>false}
      end
    end

    # The caller creates this gate once for a full closure analysis after it
    # has validated the authentic Host audit, source pins, root obligations,
    # and current world epoch. Per-record flow never rescans the emitted WAT.
    REQUIRED_GATE_TRUE = %w[
      authorized_for_candidate_classification
      compiler_full_direct
      compiler_untrimmed
      compiler_all_saved_retention
      active_generator_emission_chain_supported
      native_runtime_audit_validated
      native_callsite_coverage_complete
      host_call_json_env_entry_contract
      semantic_source_pins_supported
      full_saved_callable_and_child_roots
      receiver_lookup_graph_complete
      classref_lookup_graph_complete
      clone_callback_roots_preserved
      world_refinement_enabled
      mapped_owner_ancestry_witnesses_complete
      world_mutation_replay_complete
      clone_callback_effects_preserved
      no_unreplayed_lookup_mutation
    ].freeze

    REQUIRED_SITE_TRUE = %w[
      native_dispatch_verified
      callback_edges_preserved
      callback_results_ignored
      normal_edge_only
    ].freeze

    SOURCE_PROFILE_TOKEN = Object.new.freeze
    SITE_PROOF_TOKEN = Object.new.freeze

    class IssuedEvidence < Hash
      def initialize(values, token)
        super()
        merge!(values)
        @token = token
        freeze_tree(self)
        freeze
      end

      def genuine?(token) = @token.equal?(token)

      private

      def freeze_tree(value)
        case value
        when Hash
          value.each { |key, child| freeze_tree(key); freeze_tree(child) }
        when Array
          value.each { |child| freeze_tree(child) }
        end
        value.freeze
      end
    end

    # Hash-compatible for the once-per-analysis selector gate. The process
    # local token prevents serialized profiles from becoming source authority.
    class SourceProfile < IssuedEvidence
      def genuine? = super(NativeCloneReceiverFlow::SOURCE_PROFILE_TOKEN)
    end

    # Exact-site facts can be consumed only when this pass issued them after
    # checking the authenticated common gate and complete lookup domain.
    class SiteProof < IssuedEvidence
      def genuine? = super(NativeCloneReceiverFlow::SITE_PROOF_TOKEN)
    end
    private_constant :SourceProfile
    private_constant :IssuedEvidence
    private_constant :SiteProof

    def self.source_contract_profile(root: File.expand_path('..', __dir__), compiler_context: nil)
      root = File.expand_path(root)
      pins = CallableScopeSemanticPins.verify(root: root)
      rbs_catalog = StandardCoreRbsNormalReturns.catalog
      contract = StandardCoreRbsNormalReturns.contract('Kernel#clone')
      rbs_ok = valid_clone_rbs_contract?(contract)
      paths = (['lib/vm_object_parity.wat', 'lib/vm_object_parity.rb'] +
        SPECIAL_KIND_SOURCE_MARKERS.keys + HELPER_LOCAL_SOURCE_PINS.keys +
        ACTIVE_GENERATOR_CHAIN_PATHS).uniq.sort
      contents = paths.to_h do |relative|
        path = File.join(root, relative)
        [relative, File.file?(path) ? File.read(path) : nil]
      end
      sources = contents.transform_values { |content| content && Digest::SHA256.hexdigest(content) }
      wat = contents['lib/vm_object_parity.wat'] || ''
      ruby = contents['lib/vm_object_parity.rb'] || ''
      markers = SOURCE_MARKERS.to_h do |name, marker|
        source = name.start_with?('wat_') ? wat : ruby
        [name, source.include?(marker)]
      end
      # The WAT callback call stores its return value separately from status;
      # on success the implementation returns the copy itself. This check
      # prevents the normal-type projection from accidentally consuming the
      # user hook's value.
      ignored_callback_result = wat.include?('(local.set $t) (local.set $ignored) (local.set $s)') &&
        wat.include?('(if (local.get $s) (then (return (local.get $s) (local.get $ignored) (local.get $t))))') &&
        wat.include?('(i32.const 0) (local.get $v) (i64.const 0)')
      markers['wat_callback_result_ignored'] = ignored_callback_result
      SPECIAL_KIND_SOURCE_MARKERS.each do |relative, snippets|
        content = contents[relative] || ''
        snippets.each_with_index do |snippet, index|
          markers["special_kind_#{File.basename(relative)}_#{index}"] = content.include?(snippet)
        end
      end
      markers['ruby_kernel_clone_catalog'] = SPECIAL_KIND_SOURCE_MARKERS.fetch(
        'lib/guest_core_definitions.rb').all? do |snippet|
        (contents['lib/guest_core_definitions.rb'] || '').include?(snippet)
      end
      pinned_source_mismatches = sources.filter_map do |relative, actual|
        expected = CallableScopeSemanticPins::SOURCES[relative] || HELPER_LOCAL_SOURCE_PINS[relative]
        {'path'=>relative,'expected_sha256'=>expected,'actual_sha256'=>actual} unless expected && actual == expected
      end
      local_sources = HELPER_LOCAL_SOURCE_PINS.keys.sort.to_h do |relative|
        [relative, sources[relative]]
      end
      emission_chain = if compiler_context.nil?
        {'checked'=>false, 'supported'=>false, 'reason'=>'no compiler context supplied',
          'chains'=>{}, 'fingerprint'=>nil}
      else
        active_generator_emission_chain_profile(compiler_context: compiler_context,
          root: root, source_sha256: sources)
      end
      values = {
        'version'=>VERSION,
        'source_pin_set_sha256'=>pins['pin_set_sha256'],
        'helper_local_source_pin_set_sha256'=>HELPER_LOCAL_SOURCE_PIN_SET_SHA256,
        'helper_local_source_sha256'=>local_sources,
        'source_sha256'=>sources,
        'active_emission_chain_checked'=>emission_chain['checked'],
        'active_emission_chain_supported'=>emission_chain['supported'],
        'active_emission_chain_reason'=>emission_chain['reason'],
        'active_emission_chain_sha256'=>emission_chain['fingerprint'],
        'active_emission_chains'=>emission_chain['chains'],
        'rbs_normal_return_self'=>rbs_ok,
        'rbs_version'=>StandardCoreRbsNormalReturns::EXPECTED_RBS_VERSION,
        'rbs_contract_sources'=>contract.is_a?(Hash) ? contract['sources'] : nil,
        'rbs_source_manifest_sha256'=>rbs_catalog.is_a?(Hash) ? rbs_catalog['source_sha256'] : nil,
        'special_representation_roots'=>SPECIAL_REPRESENTATION_ROOTS,
        'markers'=>markers,
        'pinned_source_mismatches'=>pinned_source_mismatches,
        'supported'=>pins['supported'] == true && pinned_source_mismatches.empty? &&
          rbs_ok && markers.values.all? { |value| value == true } &&
          (compiler_context.nil? || emission_chain['supported'] == true),
        'callback_return_used_as_clone_result'=>false,
        'exception_status_preserved'=>markers['wat_callback_exception_propagation'] == true,
        'copy_kind'=>'ordinary_instance_same_class',
        'selection_authorized'=>false, 'retention_authorized'=>false
      }
      values['proof_fingerprint'] = source_profile_fingerprint(values)
      SourceProfile.__send__(:new, values, SOURCE_PROFILE_TOKEN)
    rescue StandardError, SystemStackError
      SourceProfile.__send__(:new, {'supported'=>false, 'version'=>VERSION,
        'rbs_normal_return_self'=>false, 'markers'=>{}, 'proof_fingerprint'=>nil,
        'selection_authorized'=>false, 'retention_authorized'=>false}, SOURCE_PROFILE_TOKEN)
    end

    def self.source_profile_fingerprint(profile)
      Digest::SHA256.hexdigest(JSON.generate({
        'version'=>VERSION,
        'source_pin_set_sha256'=>profile['source_pin_set_sha256'],
        'helper_local_source_pin_set_sha256'=>profile['helper_local_source_pin_set_sha256'],
        'rbs_version'=>profile['rbs_version'],
        'rbs_sources'=>profile['rbs_contract_sources'],
        'rbs_source_manifest_sha256'=>profile['rbs_source_manifest_sha256'],
        'source_sha256'=>profile['source_sha256'],
        'active_emission_chain_checked'=>profile['active_emission_chain_checked'],
        'active_emission_chain_supported'=>profile['active_emission_chain_supported'],
        'active_emission_chain_sha256'=>profile['active_emission_chain_sha256'],
        'special_representation_roots'=>SPECIAL_REPRESENTATION_ROOTS,
        'markers'=>profile['markers']
      }))
    end

    def self.valid_source_profile?(profile)
      return false unless profile.is_a?(SourceProfile) && profile.genuine? && profile['supported'] == true
      return false unless profile['source_pin_set_sha256'] == CallableScopeSemanticPins::PIN_SET_SHA256 &&
        profile['helper_local_source_pin_set_sha256'] == HELPER_LOCAL_SOURCE_PIN_SET_SHA256
      sources = profile['source_sha256']
      return false unless sources.is_a?(Hash)
      expected_paths = (['lib/vm_object_parity.wat', 'lib/vm_object_parity.rb'] +
        SPECIAL_KIND_SOURCE_MARKERS.keys + HELPER_LOCAL_SOURCE_PINS.keys +
        ACTIVE_GENERATOR_CHAIN_PATHS).uniq.sort
      return false unless sources.keys.sort == expected_paths
      return false unless sources.all? do |relative, actual|
        expected = CallableScopeSemanticPins::SOURCES[relative] || HELPER_LOCAL_SOURCE_PINS[relative]
        expected && actual == expected
      end
      local_sources = HELPER_LOCAL_SOURCE_PINS.keys.sort.to_h { |relative| [relative, sources[relative]] }
      return false unless profile['helper_local_source_sha256'] == local_sources
      return false unless [true, false].include?(profile['active_emission_chain_checked']) &&
        [true, false].include?(profile['active_emission_chain_supported'])
      if profile['active_emission_chain_checked'] == true
        return false unless profile['active_emission_chain_supported'] == true &&
          profile['active_emission_chains'] == expected_active_chain_rows_as_hash &&
          profile['active_emission_chain_sha256'] == active_generator_chain_fingerprint(
            expected_active_chain_rows_as_hash, full_direct: true, trim: false)
      else
        return false unless profile['active_emission_chain_supported'] == false &&
          profile['active_emission_chain_sha256'].nil? && profile['active_emission_chains'] == {}
      end
      return false unless profile['special_representation_roots'] == SPECIAL_REPRESENTATION_ROOTS &&
        profile['rbs_normal_return_self'] == true && profile['rbs_version'] == StandardCoreRbsNormalReturns::EXPECTED_RBS_VERSION &&
        profile['rbs_contract_sources'] == ['core/kernel.rbs'] && profile['markers'].is_a?(Hash) &&
        profile['markers'].values.all? { |value| value == true } && profile['pinned_source_mismatches'] == [] &&
        profile['selection_authorized'] == false && profile['retention_authorized'] == false
      profile['proof_fingerprint'] == source_profile_fingerprint(profile)
    rescue StandardError
      false
    end

    # This checks the finite active method chains on the actual production
    # compiler context. A require-only helper profile deliberately skips this
    # check; production callers must pass their already-audited generator.
    def self.active_generator_emission_chain_profile(compiler_context:, root:, source_sha256:)
      root = File.expand_path(root)
      reason = nil
      chains = {}
      supported = begin
        generator_defined = ChiburuPrototype.const_defined?(:GenericGenerator, false)
        generator_class = generator_defined ? ChiburuPrototype.const_get(:GenericGenerator, false) : nil
        if !generator_class || !compiler_context.instance_of?(generator_class)
          reason = 'compiler context is not the active GenericGenerator instance'
          false
        elsif compiler_context.instance_variable_get(:@full_direct) != true ||
            compiler_context.instance_variable_get(:@trim) != false
          reason = 'compiler context is outside full_direct true / trim false profile'
          false
        elsif !source_sha256.is_a?(Hash)
          reason = 'source hash inventory is missing'
          false
        else
          ACTIVE_GENERATOR_METHOD_CHAIN_ROWS.each do |method_name, expected|
            actual = active_method_chain_rows(compiler_context, method_name, root)
            chains[method_name] = actual
            expected_hashes = expected.map do |owner, path, line, sha256|
              {'owner'=>owner, 'path'=>path, 'line'=>line, 'sha256'=>sha256}
            end
            if actual != expected_hashes
              reason = "active #{method_name} method chain differs from reviewed execution_compiler inventory"
              break
            end
            if expected.any? do |_owner, path, _line, sha256|
                source_sha256[path] != sha256 ||
                  (CallableScopeSemanticPins::SOURCES[path] || HELPER_LOCAL_SOURCE_PINS[path]) != sha256
              end
              reason = "active #{method_name} source is not bound to a reviewed fixed pin"
              break
            end
          end
          reason.nil?
        end
      rescue StandardError, SystemStackError => error
        reason = "active generator chain inspection failed closed: #{error.class}"
        false
      end
      {
        'checked'=>true, 'supported'=>supported,
        'reason'=>reason, 'chains'=>chains,
        'fingerprint'=>supported ? active_generator_chain_fingerprint(chains,
          full_direct: true, trim: false) : nil
      }.freeze
    end

    def self.active_method_chain_rows(compiler_context, method_name, root)
      root = File.realpath(root)
      rows = []
      method = compiler_context.method(method_name)
      while method
        owner = method.owner.name
        return [] unless owner.is_a?(String)
        break if %w[Object Kernel BasicObject].include?(owner)
        return [] unless owner.start_with?('ChiburuPrototype::')
        location = method.source_location
        return [] unless location.is_a?(Array) && location.length == 2 &&
          location[0].is_a?(String) && location[1].is_a?(Integer)
        absolute = File.realpath(location[0])
        root_prefix = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
        return [] unless absolute.start_with?(root_prefix)
        relative = absolute.delete_prefix(root_prefix)
        rows << {'owner'=>owner, 'path'=>relative, 'line'=>location[1],
          'sha256'=>Digest::SHA256.file(absolute).hexdigest}
        method = method.super_method
      end
      rows
    rescue StandardError
      []
    end

    def self.expected_active_chain_rows_as_hash
      ACTIVE_GENERATOR_METHOD_CHAIN_ROWS.to_h do |method_name, expected|
        [method_name, expected.map do |owner, path, line, sha256|
          {'owner'=>owner, 'path'=>path, 'line'=>line, 'sha256'=>sha256}
        end]
      end
    end

    def self.active_generator_chain_fingerprint(chains, full_direct:, trim:)
      Digest::SHA256.hexdigest(JSON.generate({
        'profile'=>'execution_compiler', 'full_direct'=>full_direct, 'trim'=>trim,
        'chains'=>chains
      }))
    end

    def self.valid_clone_rbs_contract?(contract)
      return false unless contract.is_a?(Hash) && contract.dig('normal_type', 'kind') == 'self' &&
        contract['signature_count'] == 1 && contract['sources'] == ['core/kernel.rbs']
      signatures = contract['signatures']
      return false unless signatures.is_a?(Array) && signatures.length == 1
      signature = signatures.first
      optional_keywords = {'freeze'=>{'kind'=>'union','members'=>[
        {'kind'=>'boolean'}, {'kind'=>'class','name'=>'NilClass'}
      ]}}
      signature.is_a?(Hash) && signature.dig('normal_type', 'kind') == 'self' &&
        signature['required_positionals'] == [] && signature['optional_positionals'] == [] &&
        signature['trailing_positionals'] == [] && signature['rest_positionals'].nil? &&
        signature['required_keywords'] == {} && signature['optional_keywords'] == optional_keywords &&
        signature['rest_keywords'] == false && signature['block_required'].nil?
    rescue StandardError
      false
    end

    def initialize(snapshot, source_gate:, root: File.expand_path('..', __dir__), source_profile: nil)
      @snapshot = snapshot.is_a?(Hash) ? snapshot : {}
      @source_profile = if source_profile.nil?
        self.class.source_contract_profile(root: root)
      elsif self.class.valid_source_profile?(source_profile)
        source_profile
      else
        {'supported'=>false, 'proof_fingerprint'=>nil}
      end
      @source_gate = source_gate.is_a?(Hash) ? source_gate : {}
      @records = {}
      @records_valid = valid_records?(@snapshot['ireps'])
      @classes = @snapshot['classes'].is_a?(Hash) ? @snapshot['classes'] : {}
      @methods = @snapshot['methods'].is_a?(Hash) ? @snapshot['methods'] : {}
      @core_methods = @snapshot['core_methods'].is_a?(Hash) ? @snapshot['core_methods'] : {}
      @dispatch_methods = @core_methods.merge(@methods)
      @receiver_context = ReceiverDispatchContext.new(@snapshot)
      @cfg = CallableBodyClosure.new('ireps'=>@snapshot['ireps'].is_a?(Array) ? @snapshot['ireps'] : [])
      @operand_checker = ConstructorReceiverFlow.new(@snapshot)
      @graph_valid = @receiver_context.metadata_complete? && valid_classref_inventory?
      @class_names_by_id = @classes.each_with_object({}) do |(name, row), result|
        result[row['id']] = name if row.is_a?(Hash) && row['id'].is_a?(Integer)
      end
    rescue StandardError, SystemStackError
      @records ||= {}
      @records_valid = false
      @classes ||= {}
      @methods ||= {}
      @core_methods ||= {}
      @dispatch_methods ||= {}
      @receiver_context ||= ReceiverDispatchContext.new({'classes'=>{}})
      @cfg ||= CallableBodyClosure.new({'ireps'=>[]})
      @operand_checker ||= ConstructorReceiverFlow.new({'ireps'=>[],'classes'=>{}})
      @graph_valid = false
      @class_names_by_id ||= {}
    end

    attr_reader :source_profile

    # Shared source/world premises only; unlike clone provenance this does
    # not require an ordinary instance self or a handler-free record.
    def receiver_context_current?(world_epoch:)
      global_gate_failure(world_epoch).nil?
    end

    # Issue a source-and-lookup-domain proof for one exact static clone call.
    # NativeRuntimeEdgeAudit authenticates the implementation sources; it does
    # not choose a winner for this app IREP/pc, so this method combines that
    # common gate with the normalized instruction and complete lookup domain.
    def native_clone_site_proof_for(irep_id:, pc:, mapping:, self_context:,
        mapped_owner_ancestry_witness:, current_world_epoch:)
      failure = global_gate_failure(current_world_epoch)
      return {'proof'=>nil, 'reason'=>failure} if failure
      record = @records[irep_id]
      return {'proof'=>nil, 'reason'=>'IREP catalog is malformed or duplicated'} unless @records_valid && record
      context = mapped_ordinary_instance_bound(mapping, record, self_context,
        mapped_owner_ancestry_witness)
      return {'proof'=>nil, 'reason'=>context} if context.is_a?(String)
      instruction = record.fetch('instructions', []).find { |row| row.is_a?(Hash) && row['pc'] == pc }
      return {'proof'=>nil, 'reason'=>'clone callsite is missing from normalized IREP'} unless instruction
      op = instruction['op']
      args = instruction['args']
      selector = args.is_a?(Array) && args[1].is_a?(Integer) ? record.fetch('symbols', [])[args[1]] : nil
      return {'proof'=>nil, 'reason'=>'callsite is not an exact static clone send'} unless
        selector == 'clone' && %w[SEND0 SSEND0].include?(op) && simple_static_receiver_send?(op, args)
      owners = @receiver_context.possible_lookup_owners(context)
      return {'proof'=>nil, 'reason'=>'native Kernel#clone is outside the saved lookup-owner set'} unless
        owners.is_a?(Set) && owners.include?('Kernel') && @classes['Kernel'].is_a?(Hash)
      return {'proof'=>nil, 'reason'=>'clone lookup has a saved override, alias, UNDEF, visibility row, or unknown owner'} if
        clone_lookup_has_non_native_definition?(owners)
      return {'proof'=>nil, 'reason'=>'pinned Kernel#clone native catalog is unavailable'} unless
        @source_profile.dig('markers', 'ruby_kernel_clone_catalog') == true
      gate = @source_gate
      proof_values = {
        'proof_kind'=>'source_and_lookup_domain_proven_native_clone',
        'site'=>{'irep'=>irep_id,'pc'=>pc,'op'=>op},
        'receiver_domain_signature'=>context.signature,
        'world_epoch'=>current_world_epoch,
        'source_profile_sha256'=>@source_profile['proof_fingerprint'],
        'native_runtime_audit_wat_sha256'=>gate['native_runtime_audit_wat_sha256'],
        'native_entry'=>'ordinary_clone_entry',
        'copy_kind'=>'ordinary_instance_same_class',
        'callbacks'=>CLONE_CALLBACKS,
        'native_dispatch_verified'=>true,
        'callback_edges_preserved'=>true,
        'callback_results_ignored'=>true,
        'normal_edge_only'=>true,
        'selection_authorized'=>false,
        'retention_authorized'=>false
      }
      proof = SiteProof.__send__(:new, proof_values, SITE_PROOF_TOKEN)
      {'proof'=>proof, 'reason'=>nil}.freeze
    rescue StandardError, SystemStackError => error
      {'proof'=>nil, 'reason'=>"clone callsite proof failed closed: #{error.class}"}.freeze
    end

    def analyze_irep(irep_id, mapping:, self_context:, mapped_owner_ancestry_witness:,
        native_clone_site_proofs:, current_world_epoch:)
      record = @records[irep_id]
      reason = global_gate_failure(current_world_epoch)
      return fallback_result(irep_id, record, reason) if reason
      return fallback_result(irep_id, record, 'IREP catalog is malformed or duplicated') unless
        @records_valid && record
      context_reason = mapped_ordinary_instance_bound(mapping, record, self_context,
        mapped_owner_ancestry_witness)
      return fallback_result(irep_id, record, context_reason) if context_reason.is_a?(String)
      entry_fact = Fact.owner(context_reason)
      return fallback_result(irep_id, record, 'catch-handler records require the existing full-record control closure') unless
        record['catch_handlers'].is_a?(Array) && record['catch_handlers'].empty?
      return fallback_result(irep_id, record, 'records with child IREPs require the existing full-record callback closure') unless
        record['children'].is_a?(Array) && record['children'].empty?

      cfg = @cfg.analyze_record(record)
      return fallback_result(irep_id, record, "callable CFG is incomplete: #{cfg.fallback_reason}") unless cfg.complete?
      instructions = record['instructions']
      nregs = record['nregs']
      return fallback_result(irep_id, record, 'register table is malformed') unless
        nregs.is_a?(Integer) && nregs.positive? && nregs <= 65_535

      by_pc = instructions.each_with_index.to_h { |instruction, index| [instruction.fetch('pc'), index] }
      by_pc[record.fetch('ilen')] = instructions.length
      successors = {}
      cfg.reachable_indices.each do |index|
        edges = @cfg.send(:successors, record, index, by_pc)
        return fallback_result(irep_id, record, 'validated CFG successor lookup failed') if edges[:error]
        successors[index] = edges.fetch(:indices).select { |target| cfg.reachable_indices.include?(target) }
      end

      proofs = normalize_site_proofs(native_clone_site_proofs, irep_id, current_world_epoch,
        context_reason.signature)
      return fallback_result(irep_id, record, 'native clone site proof table is malformed or stale') unless proofs
      start = Array.new(nregs) { Fact.top('unknown argument or local register') }
      start[0] = entry_fact
      incoming = {0=>start}
      queue = [0]
      queued = Set[0]
      sites = {}
      iterations = 0

      while (index = queue.shift)
        queued.delete(index)
        iterations += 1
        return fallback_result(irep_id, record, 'receiver provenance worklist budget exceeded') if iterations > MAX_ITERATIONS
        state = incoming.fetch(index)
        instruction = instructions.fetch(index)
        op = instruction.fetch('op')
        args = instruction.fetch('args')
        return fallback_result(irep_id, record, "malformed register operands at pc #{instruction['pc']}") unless
          @operand_checker.send(:valid_register_operands?, record, op, args, nregs)

        output = state.dup
        if op == 'MOVE'
          output[args[0]] = state.fetch(args[1], Fact.top('MOVE source register is missing'))
        elsif op == 'LOADSELF'
          output[args[0]] = state.fetch(0, Fact.top('self register is missing'))
        elsif op == 'ENTER'
          output[1..] = Array.new([nregs - 1, 0].max) { Fact.top('formal argument register') }
        elsif SENDS.include?(op)
          selector = record.fetch('symbols', [])[args[1]]
          return fallback_result(irep_id, record, "malformed selector at pc #{instruction['pc']}") unless
            selector.is_a?(String) && selector.valid_encoding?
          static_receiver_site = simple_static_receiver_send?(op, args)
          receiver_reg = op.start_with?('SSEND') ? 0 : args[0]
          receiver_fact = if static_receiver_site
            state.fetch(receiver_reg, Fact.top('send receiver register is missing'))
          else
            Fact.top('block, splat, keyword, or non-static send may reenter before lookup')
          end
          key = [irep_id, instruction.fetch('pc'), op]
          result_fact = if selector == 'clone' && %w[SEND0 SSEND0].include?(op) &&
              static_receiver_site && valid_clone_site_proof?(proofs[key], key, current_world_epoch,
                receiver_fact) &&
              receiver_fact.owner? && ordinary_bound?(receiver_fact.bound)
            Fact.owner(receiver_fact.bound)
          else
            Fact.top(selector == 'clone' ? 'clone dispatch lacks a complete native proof' : 'ordinary send result is not tracked')
          end
          site = {'site'=>{'irep'=>irep_id,'pc'=>instruction.fetch('pc'),'op'=>op},
            'selector'=>selector, 'receiver_fact'=>receiver_fact,
            'result_fact'=>result_fact, 'clone_normal_result'=>selector == 'clone' && result_fact.owner?,
            'native_clone_proof_kind'=>proofs[key] && proofs[key]['proof_kind'],
            'native_clone_proof_applied'=>selector == 'clone' && result_fact.owner?,
            'static_receiver_send'=>static_receiver_site,
            'argument_shape'=>static_receiver_site ? 'fixed_positional_no_block_or_keywords' : 'top',
            'native_clone_callbacks'=>selector == 'clone' ? CLONE_CALLBACKS : [],
            'callback_result_used'=>false, 'exception_edges'=>selector == 'clone' ? 'normal-successor-only' : 'not-modeled'}
          sites[key] = sites.key?(key) ? merge_site(sites[key], site) : site
          output[args[0]] = result_fact
          if %w[SENDB SSENDB].include?(op)
            output.map! { Fact.top('block send may invoke an external saved callback') }
          elsif WORLD_MUTATION_SELECTORS.include?(selector)
            output.map! { Fact.top('reachable selector may change lookup metadata') }
          end
        elsif WORLD_MUTATION_OPS.include?(op)
          output.map! { Fact.top('reachable opcode may change lookup metadata') }
        elsif op == 'APOST'
          output.map! { Fact.top('APOST register effects are not modeled') }
        elsif (local_effect = OpcodeRegisterEffects.describe(record, instruction)).local_normal?
          local_effect.writes.each { |register| output[register] = Fact.top("unmodeled #{op} result") }
        elsif ConstructorReceiverFlow::DEST_A_OPS.include?(op)
          output[args[0]] = Fact.top("unmodeled #{op} result")
        elsif !ConstructorReceiverFlow::PRESERVE_OPS.include?(op)
          return fallback_result(irep_id, record, "unmodeled register effects for #{op}")
        end

        successors.fetch(index, []).each do |target|
          joined = incoming.key?(target) ? join_registers(incoming.fetch(target), output) : output
          next if register_states_equal?(incoming[target], joined)
          incoming[target] = joined
          unless queued.include?(target)
            queue << target
            queued << target
          end
        end
      end

      Result.new(irep_id: irep_id,
        send_sites: sites.values.sort_by { |row| [row.dig('site','pc'), row.dig('site','op')] }.freeze,
        complete: true, fallback_reason: nil, world_epoch: current_world_epoch,
        callbacks_preserved: true, normal_edge_only: true).freeze
    rescue StandardError, SystemStackError => error
      fallback_result(irep_id, @records[irep_id], "clone receiver provenance failed closed: #{error.class}")
    end

    private

    def global_gate_failure(current_world_epoch)
      gate = @source_gate
      return 'native clone source family is not supported by the pinned source/RBS profile' unless
        @source_profile['supported'] == true
      return 'source gate is malformed or bound to another snapshot' unless gate['snapshot'].equal?(@snapshot)
      return 'source gate is incomplete' unless REQUIRED_GATE_TRUE.all? { |field| gate[field] == true }
      return 'candidate-only source gate claims selection or retention authority' unless
        gate['selection_authorized'] == false && gate['retention_authorized'] == false
      return 'source gate source-family fingerprint is stale' unless
        gate['source_profile_sha256'] == @source_profile['proof_fingerprint']
      return 'source gate audit identity is malformed' unless
        gate['native_runtime_audit_wat_sha256'].is_a?(String) && gate['native_runtime_audit_wat_sha256'].match?(/\A[0-9a-f]{64}\z/)
      return 'source gate world epoch is stale' unless gate['world_epoch'].is_a?(Integer) &&
        current_world_epoch.is_a?(Integer) && gate['world_epoch'] == current_world_epoch
      return 'class or ClassRef lookup graph is incomplete' unless @graph_valid
      nil
    end

    def valid_records?(ireps)
      return false unless ireps.is_a?(Array)
      ireps.all? do |record|
        valid = record.is_a?(Hash) && record['id'].is_a?(Integer) && !@records.key?(record['id'])
        @records[record['id']] = record if valid
        valid
      end
    end

    def valid_classref_inventory?
      objects = @snapshot['objects']
      return false unless objects.is_a?(Array) && objects.all? { |row| row.is_a?(Hash) && row['id'].is_a?(Integer) }
      return false unless objects.map { |row| row['id'] }.uniq.length == objects.length
      classref_rows = objects.select { |row| row['kind'] == 'ClassRef' }
      return false unless classref_rows.all? do |row|
        name = row['name']
        next false unless name.is_a?(String) && @classes.key?(name)
        class_row = @classes.fetch(name)
        singleton = class_row['singleton_class'] || "SingletonClass:#{name}"
        # Missing generated singleton rows are valid only when there is no
        # explicit saved pointer. The Class -> Module -> Object ancestry is
        # still checked below and covers ordinary ClassRef owners.
        next false if class_row['singleton_class'] && !@classes.key?(singleton)
        if @classes.key?(singleton)
          singleton_owners = @operand_checker.send(:constant_ancestors, singleton)
          next false unless singleton_owners.is_a?(Array)
        end
        true
      end
      class_owners = @operand_checker.send(:constant_ancestors, 'Class')
      class_owners.is_a?(Array) && class_owners.include?('Class')
    rescue StandardError
      false
    end

    def mapped_ordinary_instance_bound(mapping, record, self_context, mapped_owner_ancestry_witness)
      return 'method mapping is malformed' unless mapping.is_a?(String) && mapping.include?('#')
      return 'mapping does not point at the requested IREP' unless @dispatch_methods[mapping] == record['id']
      mapped_owner, = split_mapping(mapping)
      mapped_bound = @receiver_context.for_mapping(mapping)
      return 'mapping owner has no complete lookup context' unless mapped_bound
      return 'singleton-class or module mapping cannot seed ordinary-instance clone flow' unless ordinary_bound?(mapped_bound)
      return 'current entry self context is TOP or not a receiver bound' unless ordinary_bound?(self_context)
      return 'mapped owner ancestry witness is missing or mismatched' unless
        valid_owner_ancestry_witness?(mapped_owner_ancestry_witness, mapping, record, self_context)
      # The work-item context must describe the actual ordinary receiver and
      # be the same class or a subclass of the mapped method owner. A saved
      # Closure/child/eval entry has TOP self even if this IREP also appears
      # in the method map, so it cannot borrow the mapping's owner bound.
      actual_ancestors = @operand_checker.send(:constant_ancestors, self_context.anchor)
      return 'entry self context does not prove the mapped owner is on this receiver' unless
        actual_ancestors.is_a?(Array) && actual_ancestors.include?(mapped_owner)
      owners = @receiver_context.possible_lookup_owners(self_context)
      return 'candidate lookup owner set is incomplete' unless owners.is_a?(Set) && owners.include?(self_context.anchor)
      return 'ClassRef lookup can contain the current entry owner' if classref_can_contain?(self_context.anchor)
      return 'receiver domain intersects a non-kind-4 representation family' unless
        generic_instance_family?(self_context.anchor)
      return 'clone lookup has a saved override, alias, UNDEF, visibility row, or unknown owner' if
        clone_lookup_has_non_native_definition?(owners)
      self_context
    rescue StandardError
      'mapping receiver ancestry proof failed closed'
    end

    def valid_owner_ancestry_witness?(proof, mapping, record, self_context)
      proof.is_a?(Hash) &&
        proof['kind'] == 'mapped_owner_ancestry_witness' &&
        proof['mapping'] == mapping &&
        proof['irep_id'] == record['id'] &&
        proof['self_context_signature'] == self_context.signature
    rescue StandardError
      false
    end

    def ordinary_bound?(bound)
      return false unless bound.is_a?(ReceiverDispatchContext::Bound) &&
        bound.kind == 'owner_ancestor' && bound.anchor.is_a?(String) && @classes.key?(bound.anchor)
      row = @classes.fetch(bound.anchor)
      row['module'] != true && !bound.anchor.start_with?('SingletonClass:', 'SingletonObject:') &&
        !row.key?('singleton_of')
    rescue StandardError
      false
    end

    def classref_can_contain?(owner)
      # Any ClassRef's ordinary class chain starts at Class. A represented
      # per-class singleton chain can add modules or singleton-class owners;
      # missing generated singleton rows cannot add an ordinary class owner.
      class_owners = @operand_checker.send(:constant_ancestors, 'Class')
      return true unless class_owners.is_a?(Array)
      return true if class_owners.include?(owner)
      @snapshot.fetch('objects').select { |row| row['kind'] == 'ClassRef' }.any? do |row|
        class_row = @classes.fetch(row.fetch('name'))
        singleton = class_row['singleton_class'] || "SingletonClass:#{row.fetch('name')}"
        next false unless @classes.key?(singleton)
        owners = @operand_checker.send(:constant_ancestors, singleton)
        owners.nil? || owners.include?(owner)
      end
    rescue StandardError
      true
    end

    # Bound means the dynamic receiver lookup chain contains its anchor. A
    # start class whose chain contains both that anchor and any special-kind
    # root is therefore a possible non-kind-4 receiver. This tests both
    # directions (Object intersects all special classes; a custom subclass of
    # Hash/Range intersects its special root) and fails closed on any missing
    # class/ancestry metadata.
    def generic_instance_family?(anchor)
      roots = SPECIAL_REPRESENTATION_ROOTS.to_set
      return false unless roots.all? { |name| @classes.key?(name) }
      @classes.each do |start, row|
        return false unless row.is_a?(Hash)
        next if row['module'] == true || start.start_with?('SingletonClass:', 'SingletonObject:')
        ancestry = @operand_checker.send(:constant_ancestors, start)
        return false unless ancestry.is_a?(Array)
        next unless ancestry.include?(anchor)
        return false if ancestry.any? { |name| roots.include?(name) }
      end
      true
    rescue StandardError
      false
    end

    def clone_lookup_has_non_native_definition?(owners)
      return true unless owners.is_a?(Set)
      aliases = @snapshot.fetch('method_native_aliases', {})
      return true unless aliases.is_a?(Hash) &&
        @snapshot['method_visibility'].is_a?(Hash) &&
        @snapshot['method_definition_names'].is_a?(Hash)
      %w[methods core_methods].each do |field|
        rows = @snapshot[field]
        return true unless rows.is_a?(Hash)
        rows.each do |mapping, target|
          owner, selector = split_mapping(mapping)
          next unless selector == 'clone'
          return true unless owner && @classes.key?(owner) && target.is_a?(Integer) && @records.key?(target)
          return true if owners.include?(owner)
        end
      end
      %w[method_native_aliases method_visibility method_definition_names].each do |field|
        rows = field == 'method_native_aliases' ? aliases : @snapshot.fetch(field)
        rows.each do |mapping, value|
          owner, selector = split_mapping(mapping)
          next unless selector == 'clone'
          return true unless owner && @classes.key?(owner)
          return true if owners.include?(owner)
          return true if field == 'method_native_aliases' &&
            (!value.is_a?(Hash) || !value['owner'].is_a?(String) || !value['name'].is_a?(String))
          return true if field == 'method_definition_names' && value != 'clone'
        end
      end
      return true unless @classes.all? do |name, row|
        next false unless row.is_a?(Hash)
        undefined = row.fetch('undefined_methods', [])
        native = row.fetch('native_methods', [])
        removed_native = row.fetch('removed_native_methods', [])
        undefined.is_a?(Array) && undefined.all? { |selector| selector.is_a?(String) } &&
          native.is_a?(Array) && native.all? { |selector| selector.is_a?(String) } &&
          removed_native.is_a?(Array) && removed_native.all? { |selector| selector.is_a?(String) } &&
          (!owners.include?(name) || (!undefined.include?('clone') &&
            !native.include?('clone') && !removed_native.include?('clone')))
      end
      # An owner not represented in the class graph cannot be ruled out as a
      # hidden alias/override if its saved definition uses the clone selector.
      aliases_valid = aliases.keys.all? do |mapping|
        owner, selector = split_mapping(mapping)
        selector != 'clone' || (owner && @classes.key?(owner))
      end
      !aliases_valid
    rescue StandardError
      true
    end

    # The only call shapes whose receiver fact is consumed are static sends
    # with no block, splat, or keyword expansion. Those forms can trigger
    # user conversion/reentry before method lookup and therefore stay TOP.
    def simple_static_receiver_send?(op, args)
      return false unless %w[SEND SEND0 SSEND SSEND0].include?(op)
      return args.length == 2 if %w[SEND0 SSEND0].include?(op)
      args.length == 3 && args[2].is_a?(Integer) && args[2].between?(0, 14)
    rescue StandardError
      false
    end

    def split_mapping(mapping)
      return [nil, nil] unless mapping.is_a?(String) && mapping.include?('#')
      mapping.rpartition('#').values_at(0, 2)
    end

    def normalize_site_proofs(rows, irep_id, world_epoch, receiver_domain_signature)
      return unless rows.is_a?(Array)
      keys = Set.new
      output = {}
      rows.each do |row|
        return unless row.is_a?(SiteProof) && row.genuine? && row['site'].is_a?(Hash)
        site = row['site']
        key = [site['irep'], site['pc'], site['op']]
        return unless site['irep'] == irep_id && site['pc'].is_a?(Integer) &&
          %w[SEND0 SSEND0].include?(site['op']) && !keys.include?(key)
        return unless row['world_epoch'] == world_epoch &&
          row['source_profile_sha256'] == @source_profile['proof_fingerprint'] &&
          row['native_runtime_audit_wat_sha256'] == @source_gate['native_runtime_audit_wat_sha256'] &&
          row['proof_kind'] == 'source_and_lookup_domain_proven_native_clone' &&
          row['receiver_domain_signature'] == receiver_domain_signature &&
          row['native_entry'] == 'ordinary_clone_entry' &&
          row['copy_kind'] == 'ordinary_instance_same_class' &&
          row['callbacks'] == CLONE_CALLBACKS
        return unless REQUIRED_SITE_TRUE.all? { |field| row[field] == true }
        keys << key
        output[key] = row
      end
      output
    rescue StandardError
      nil
    end

    def valid_clone_site_proof?(proof, key, world_epoch, receiver_fact)
      proof.is_a?(SiteProof) && proof.genuine? &&
        proof['site'] == {'irep'=>key[0], 'pc'=>key[1], 'op'=>key[2]} &&
        proof['world_epoch'] == world_epoch && proof['native_entry'] == 'ordinary_clone_entry' &&
        receiver_fact.owner? && proof['receiver_domain_signature'] == receiver_fact.bound.signature &&
        proof['proof_kind'] == 'source_and_lookup_domain_proven_native_clone' &&
        proof['copy_kind'] == 'ordinary_instance_same_class' &&
        proof['callbacks'] == CLONE_CALLBACKS && REQUIRED_SITE_TRUE.all? { |field| proof[field] == true }
    end

    def join_registers(left, right)
      return Array.new([left.length, right.length].min) { Fact.top('register table shape differs at CFG join') } unless left.length == right.length
      left.zip(right).map { |a, b| a.join(b) }
    end

    def register_states_equal?(left, right)
      left.is_a?(Array) && right.is_a?(Array) && left.length == right.length &&
        left.zip(right).all? do |a, b|
          a.is_a?(Fact) && b.is_a?(Fact) &&
            (a.top? && b.top? || a.owner? && b.owner? && a.bound.signature == b.bound.signature)
        end
    end

    def merge_site(left, right)
      left.merge('receiver_fact'=>left.fetch('receiver_fact').join(right.fetch('receiver_fact')),
        'result_fact'=>left.fetch('result_fact').join(right.fetch('result_fact')),
        'clone_normal_result'=>left.fetch('clone_normal_result') && right.fetch('clone_normal_result'))
    end

    def fallback_result(irep_id, record, reason)
      rows = []
      if record.is_a?(Hash) && record['instructions'].is_a?(Array)
        record['instructions'].each do |instruction|
          next unless instruction.is_a?(Hash) && SENDS.include?(instruction['op']) &&
            instruction['args'].is_a?(Array) && instruction['args'][1].is_a?(Integer)
          selector = record.fetch('symbols', [])[instruction['args'][1]] rescue nil
          next unless selector.is_a?(String)
          top = Fact.top(reason.to_s)
          rows << {'site'=>{'irep'=>irep_id,'pc'=>instruction['pc'],'op'=>instruction['op']},
            'selector'=>selector, 'receiver_fact'=>top, 'result_fact'=>top,
            'clone_normal_result'=>false, 'native_clone_callbacks'=>selector == 'clone' ? CLONE_CALLBACKS : [],
            'callback_result_used'=>false, 'exception_edges'=>'not-modeled'}
        end
      end
      Result.new(irep_id: irep_id, send_sites: rows.freeze, complete: false,
        fallback_reason: reason.to_s.freeze,
        world_epoch: @source_gate['world_epoch'], callbacks_preserved: false,
        normal_edge_only: false).freeze
    end
  end
end
