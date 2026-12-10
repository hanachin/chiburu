# frozen_string_literal: true

require 'digest'
require 'json'
require 'objspace'
require_relative 'native_runtime_edge_audit'
require_relative 'callable_scope_semantic_pins'

module ChiburuPrototype
  # A narrowly scoped selector-catalog effect classification. It permits a
  # body-only closure to avoid widening merely because an audited enumerator
  # returns metadata names. It never authorizes metadata or mapping deletion.
  module MetadataEnumerationEffects
    VERSION = 'metadata-enumeration-effects-v144'.freeze
    SCOPE = 'body_only_metadata_retained'.freeze
    DSL_PATH = File.expand_path('metadata_enumeration_effects.json', __dir__).freeze
    DSL_SHA256 = 'a3a25019171bc5449c291790556fd4e07b730ef91a4f63b7fe78e2e58fb049e8'.freeze
    AUTHENTIC_ASSESSMENTS = ObjectSpace::WeakMap.new

    GROUPS = {
      'method_inventory'=>%w[methods singleton_methods instance_methods public_methods
        private_methods protected_methods public_instance_methods private_instance_methods
        protected_instance_methods].freeze,
      'constant_inventory'=>%w[constants].freeze,
      'global_inventory'=>%w[global_variables].freeze,
      'class_variable_inventory'=>%w[class_variables].freeze,
      'instance_variable_inventory'=>%w[instance_variables].freeze,
      'all_symbol_inventory'=>%w[all_symbols].freeze
    }.freeze
    SELECTORS = GROUPS.values.flatten.sort.freeze
    ROOT_CHECKS = %w[saved_method_descriptor_shapes saved_closure_descriptors
      saved_method_and_unbound_method_values saved_method_closure_descriptors
      fixed_helpers native_enumerator_helpers no_saved_frame_or_continuation_objects
      nested_child_ireps autoload_roots source_bound_host_entry_and_resume_semantics].sort.freeze
    ROOT_COUNTS = %w[closures method_values method_closures fixed_helpers
      nested_child_references autoload_descriptors pending_autoload_targets_omitted].sort.freeze

    SOURCE_SHA256 = {
      'lib/selector_body_release.rb'=>'656a6e63c51366e443035f41cb4f627fa95efd8e34468090a1cad2850d90f48b',
      'lib/native_runtime_edge_audit.rb'=>'37b515f6c5d74802bf21ae70f1b0b5bd025fda33b0f72237046210903ebce0f3',
      'lib/callable_scope_semantic_pins.rb'=>'e8c4df62cb17ca67af79510643b38fee0fb4929ca8c75f231e631d08ec137f26',
      'lib/generic_generator.rb'=>'85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60',
      'lib/lexical_super_runtime.rb' => '1a704f98469de8cf81679316bef73acd66be79668d809b02baa78d2e6784aad1',
      'lib/frame_transfer_ir.rb' => '940481492689318e41b954833371769dca617be4eaca361323a9507b90d233fd',
      'lib/native_continuation_ir.rb' => 'cf4c53581b6b76ab67d771ae5d5f30fd455f22eb57118d9a80b993fe6d75b985',
      'lib/irep_frame_ir.rb' => '005c9fca3a016f665bbd516f955af6d7b71851ce22cb5f08a281b66c63187b60',
      'lib/vm_interpreter_ir.rb' => '345a194a5b99c6e973d0152d863b4ee88d8b527cce059f6cc291522c096fc0f4',
      'lib/irep_runtime_ir.rb' => '157df9e852f04e6b14820db31f71256953769cf41145cd6f385bacd089b6fb05',
      'lib/irep_storage_ir.rb' => 'eef65f201e2327e65e2943e43c8e712c5cff00d1a872c4f31aa6c205f12aaf32',
      'lib/irep_send_ir.rb' => 'f1f8274b80877a0620dc82463c92c0240ee43cd6575c96be225f8a5bf03a5318',
      'lib/irep_enter_ir.rb' => 'da78d51d6ae879d00d455667fde6af1ae983c864678e1f45149e4df37415ed2d',
      'lib/irep_value_ir.rb' => 'e9d2583507092b9e82296ce9d6dc4cf4abe868bd2c9a83f1bbe8b469e1e5d94e',
      'lib/irep_control_ir.rb' => '6f4a0e8b7ba9491307965e4df9cd654c245d5dfd90a0d1df125936b57ec2a086',
      'lib/irep_body_ir.rb' => 'eea5a19af2c9197fc1a3bf874adbf44df0f8ea1d744d90508d92c796e5c26eab',
      'lib/irep_operand_ir.rb' => '7c6aa5cea6c4803b3f70562716ad5d56aa77201a8acd9b628874a074aaf45f4a',
      'lib/vm_call_origin_ir.rb' => '326fd4fe8534df7c76e03b224225f6e024b281b2b797aef546ba838ee3ed1934',
      'lib/proc_runtime_ir.rb' => '5a04b6bd72519110c3fc71d6ed08f958a294b09949b70ed88eeccc5466dec7a8',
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
      'lib/exception_runtime_ir.rb' => '3573f8e02e893ad2998b99c1716c331a47a3c6a640b4c625d8ec577cde242731',
      'lib/backref_ir.rb' => 'e797babfed60e99f397c9758df6ab183459c97dd41fb9a0ace2aafed322d04da',
      'lib/event_finish_ir.rb' => '59603791ea1db62dfdbdc3edcbafce064fa6944d08d42665940eb854d56359eb',
      'lib/irep_leaf_ir.rb' => 'f7909476111e9a889f4af2fde93b867b7f1a89acac6c960974362739285b977b',
      'lib/source_site_ir.rb' => 'f5200494ca6a93810c30896d03ec1d24a281efcba8838c19c4fa327b7d9a255e',
      'lib/vm_dispatch_ir.rb' => '332f39f6a9b035242eef5fe1a05e204166e2453256af0733ab3e20c5a94d66f6',
      'lib/coroutine_ir.rb' => '3c2e4d1c0b73b91b025850896919b81f8f56ba66fc39bcc04cb7ef335ae83fe8',
      'lib/shared_frame_ir.rb' => 'bbe1ec7c14ee910ff0a6121a8fdb037885dd34ab5ee7e68a7aecfe9ec50f68b5',
      'lib/irep_flow_ir.rb' => 'eb6a4938e56eff18d9bbf6356411387c027fabb3474d0cdd918d0de5b9cba59f',
      'lib/module_ir.rb' => '5ebc37b99ed982ddcbd3694518cb40904d18542580c4ddbae28bba8c21851796',
      'lib/generic_runtime.wat'=>'3c1b81662212f72e8182ac346cbb80ce37a8daad168e74da9250bd662842c42e',
      'lib/app_collections.rb'=>'1db0b1678ffe1cf4b3c19b14c091b0bcfb362ad540e44ec586e0606ac2d43a6b',
      'lib/app_collection_lowering.rb'=>'6fc015d3b60aaa3000cb71673e0465521d1d674796d2a2a67a973f44cb9d095a',
      'lib/vm_object_parity.rb'=>'ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333',
      'lib/vm_object_parity.wat'=>'4394c0b32b5387f5779c61d51305e7f657e4fc5112df12a3c0ede960dcffec01',
      'lib/vm_scalar_parity.rb'=>'a274e6d5cda670510247439adc175a8e370e5fb1c808e4b405ed7ef689573db5',
      'lib/vm_scalar_parity.wat'=>'f570cdea0a75088c25b9e33c0259d1cf5023d25c88dff411ae9c44274657293d',
      'lib/core_library_source.rb'=>'e50f0b5fdd013827e44a3072e475ed796d959ddc3a9c5c4e134b8c240774dec0',
      'lib/core/parity/mixins.rb'=>'c0d489789d5b62fec2674e0af1fd61d0c05f26285db51a9130baa1ac3d220a58'
    }.freeze

    REQUIRED_RELEASE_PARAMETERS = [[:keyreq, :generator],
      [:keyreq, :runtime_edge_audit]].freeze
    REQUIRED_RELEASE_LINE = 13
    REQUIRED_AUDIT_VALIDATOR_LINE = 186
    REQUIRED_ROOT_METHOD = 'native_root_obligation_status'.freeze

    module_function

    def selector?(selector)
      SELECTORS.include?(selector.to_s)
    rescue StandardError
      false
    end

    # Assess the common source and root gates once per closure analysis. In
    # particular, the closure has just refreshed the actual immutable audit;
    # re-running its 82 MB WAT self-scan for every reflection site is wasteful.
    # The result is diagnostic/candidate classification only and is never
    # trusted as a serialized compiler authorization.
    def assess_all(audit:, audit_validation:, compiler_context:, snapshot:,
                   semantic_pins:, closure_context:, selectors: SELECTORS)
      selector_list = Array(selectors).map { |selector| selector.to_s.dup }
      return denied(nil, 'selector set is empty, duplicated, or outside the reviewed metadata enumeration DSL') if
        selector_list.empty? || selector_list.uniq != selector_list || selector_list.any? { |selector| !selector?(selector) }

      root = File.expand_path('..', __dir__)
      dsl_state, dsl = verify_dsl
      source_state = verify_sources(root)
      callable_pins = CallableScopeSemanticPins.verify(root: root, generator: compiler_context)
      generator_class = if ChiburuPrototype.const_defined?(:GenericGenerator, false)
        ChiburuPrototype.const_get(:GenericGenerator, false)
      end
      body_state = active_body_state(compiler_context, snapshot, generator_class)
      generator_state = body_state.fetch('consistent') &&
        compiler_context.instance_variable_get(:@snapshot).equal?(snapshot) &&
        compiler_context.instance_variable_get(:@full_direct) == true &&
        compiler_context.instance_variable_get(:@retention_mode) == 'all_saved' &&
        compiler_context.instance_variable_get(:@full_retention) == 'all_saved' &&
        compiler_context.instance_variable_get(:@trim) == false

      audit_is_result = defined?(NativeRuntimeEdgeAudit::Result) &&
        audit.instance_of?(NativeRuntimeEdgeAudit::Result) && audit.frozen?
      validation_state = audit_validation.is_a?(Hash) &&
        audit_validation['attempted'] == true &&
        audit_validation['validated_for_compiler_context'] == true &&
        closure_context_validation_matches?(closure_context, audit, compiler_context,
          snapshot, audit_validation)
      # SelectorExecutionClosure#analyze has just called
      # validate_for_compiler_context, including the full WAT self-scan. Check
      # the same actual Result's immutable digests against current state here;
      # do not repeat that scan per enumerator selector.
      audit_current = audit_is_result && generator_state && validation_state &&
        audit.entry_contract == 'host_call_json_env' && current_audit_context?(audit,
          compiler_context, snapshot, root)
      audit_state = audit_current && audit.coverage_complete? == true &&
        audit.full_mapping_retention_required? == true
      pins_state = callable_pins.is_a?(Hash) && callable_pins['supported'] == true &&
        semantic_pins.is_a?(Hash) && semantic_pins['supported'] == true &&
        callable_pins['pin_set_sha256'] == semantic_pins['pin_set_sha256']
      release_state = release_consumer_source_bound?(root)
      root_state, root_status = current_root_obligations(closure_context, audit,
        compiler_context, snapshot)

      conditions = {
        'reviewed_selector_set_and_dsl'=>dsl_state && selector_list.all? { |selector| selector?(selector) },
        'enumeration_implementation_sources_pinned'=>source_state,
        'actual_generic_generator_all_saved_metadata_host_context'=>generator_state == true,
        'actual_current_host_call_json_env_audit'=>audit_state == true,
        'audit_validation_matches_closure_context'=>validation_state == true,
        'callable_semantic_source_pins_current'=>pins_state == true,
        'unchanged_body_only_metadata_consumer'=>release_state == true,
        'fresh_complete_native_root_obligations'=>root_state == true
      }
      unresolved = conditions.filter_map { |name, passed| name unless passed }
      result = {
        'version'=>VERSION,
        'selectors'=>selector_list,
        'scope'=>SCOPE,
        'status'=>unresolved.empty? ? 'SOURCE_BOUND_BODY_ONLY_METADATA_ENUMERATION_CANDIDATE' : 'METADATA_ENUMERATION_GATE_DENIED',
        'authorized_for_candidate_classification'=>unresolved.empty?,
        'conditions'=>conditions,
        'unresolved'=>unresolved,
        'effect_classification'=>'enumerator helper reads retained metadata and does not execute enumerated Ruby method bodies',
        'native_effect_limit'=>'No general purity, exception, heap, allocation, or user-override effect claim is made; those runtime behaviors remain retained and ordinary overrides are scanned.',
        'metadata_retention_obligation'=>metadata_retention_obligation(root, unresolved.empty?, body_state),
        'active_body_state'=>body_state,
        'current_pin_set_sha256'=>callable_pins.is_a?(Hash) ? callable_pins['pin_set_sha256'] : nil,
        'native_audit_wat_sha256'=>audit_is_result ? audit.wat_sha256 : nil,
        'root_obligations'=>root_status,
        'preservation_policy'=>preservation_policy,
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'method_mapping_deletion_authorized'=>false,
        'descriptor_deletion_authorized'=>false,
        'effect_proof'=>false
      }
      result = immutable(result)
      AUTHENTIC_ASSESSMENTS[result] = true
      result
    rescue StandardError, SystemStackError => error
      denied(nil, "metadata enumeration gate failed closed: #{error.class}")
    end

    # Compatibility/convenience entry point for a one-selector review. Closure
    # integration should use assess_all once and project each observed site.
    def assess(selector:, audit:, audit_validation:, compiler_context:, snapshot:,
               semantic_pins:, closure_context:)
      selector = selector.to_s
      assessment = assess_all(audit: audit, audit_validation: audit_validation,
        compiler_context: compiler_context, snapshot: snapshot,
        semantic_pins: semantic_pins, closure_context: closure_context,
        selectors: [selector])
      for_selector(assessment, selector)
    rescue StandardError, SystemStackError => error
      denied(selector, "metadata enumeration gate failed closed: #{error.class}")
    end

    # Produces a site-specific immutable projection from the one common gate.
    # No argument to this projection is evidence authority: only a report
    # returned by assess_all in the current analysis is used by the closure.
    def for_selector(assessment, selector)
      selector = selector.to_s.dup
      return denied(selector, 'selector is outside the reviewed metadata enumeration DSL') unless selector?(selector)
      return denied(selector, 'common metadata enumeration assessment is missing or malformed') unless
        assessment.is_a?(Hash) && AUTHENTIC_ASSESSMENTS[assessment] == true &&
          assessment['version'] == VERSION &&
          assessment['scope'] == SCOPE && assessment['selectors'].is_a?(Array)
      return denied(selector, 'selector was not included in the common metadata assessment') unless
        assessment['selectors'].include?(selector)

      immutable(assessment.merge('selector'=>selector))
    rescue StandardError, SystemStackError => error
      denied(selector, "metadata enumeration projection failed closed: #{error.class}")
    end

    def active_body_state(generator, snapshot, generator_class)
      return {'consistent'=>false,'state'=>'unknown'} unless
        generator_class && generator.instance_of?(generator_class) && snapshot.is_a?(Hash)
      rows = snapshot.fetch('ireps')
      return {'consistent'=>false,'state'=>'unknown'} unless
        rows.is_a?(Array) && rows.all? { |row| row.is_a?(Hash) && row['id'].is_a?(Integer) }
      ids = rows.map { |row| row['id'] }.sort
      return {'consistent'=>false,'state'=>'unknown'} unless ids.uniq == ids
      active_ids = generator.instance_variable_get(:@active_ids)
      active_ireps = generator.instance_variable_get(:@active_ireps)
      compiled = generator.instance_variable_get(:@compiled)
      active_methods = generator.instance_variable_get(:@active_methods)
      current_ids = active_ids.respond_to?(:to_a) ? active_ids.to_a.sort : nil
      body_consistent = current_ids.is_a?(Array) && current_ids.uniq == current_ids &&
        (current_ids - ids).empty? && active_ireps.is_a?(Array) &&
        active_ireps.all? { |row| row.is_a?(Hash) && row['id'].is_a?(Integer) } &&
        active_ireps.map { |row| row['id'] }.sort == current_ids &&
        compiled.is_a?(Hash) && compiled.keys.sort == current_ids
      metadata_consistent = active_methods.is_a?(Hash) && active_methods == snapshot.fetch('methods')
      consistent = body_consistent && metadata_consistent
      {'consistent'=>consistent,
        'state'=>!consistent ? 'inconsistent' : current_ids == ids ? 'all_snapshot_bodies_active' : 'snapshot_body_subset_active',
        'active_irep_count'=>current_ids&.length,
        'snapshot_irep_count'=>ids.length,
        'active_ids_are_snapshot_subset'=>body_consistent,
        'all_method_mappings_active'=>metadata_consistent,
        'body_set_origin'=>'not_claimed_by_metadata_enumerator'}
    rescue StandardError
      {'consistent'=>false,'state'=>'unknown'}
    end
    private_class_method :active_body_state

    def verify_dsl
      verify_dsl_bytes(File.binread(DSL_PATH), expected_sha256: DSL_SHA256)
    rescue StandardError
      [false, nil]
    end
    private_class_method :verify_dsl

    def verify_dsl_bytes(bytes, expected_sha256:)
      return [false, nil] unless Digest::SHA256.hexdigest(bytes) == expected_sha256
      data = JSON.parse(bytes)
      return [false, data] unless data.is_a?(Hash)
      group_selectors = data.fetch('groups').transform_values { |row| row.fetch('selectors') }
      valid = data.is_a?(Hash) && data['version'] == VERSION && data['scope'] == SCOPE &&
        group_selectors == GROUPS && data.fetch('source_sha256') == SOURCE_SHA256 &&
        data.fetch('claim').is_a?(String) && !data.fetch('claim').empty? &&
        data.fetch('preserved_consumers').is_a?(Array) &&
        data.fetch('retained_metadata').is_a?(Array) &&
        data.fetch('never_authorizes').is_a?(Array)
      [valid, data]
    rescue StandardError
      [false, nil]
    end
    private_class_method :verify_dsl_bytes

    def verify_sources(root)
      SOURCE_SHA256.all? do |relative, expected|
        path = File.join(root, relative)
        File.file?(path) && Digest::SHA256.file(path).hexdigest == expected
      end
    rescue StandardError
      false
    end
    private_class_method :verify_sources

    def release_consumer_source_bound?(root)
      # The frontier-only diagnostic driver does not need SelectorBodyRelease;
      # load its actual implementation lazily when this gate is evaluated.
      require_relative 'selector_body_release' unless
        ChiburuPrototype.const_defined?(:SelectorBodyRelease, false)
      return false unless ChiburuPrototype.const_defined?(:SelectorBodyRelease, false)
      release = ChiburuPrototype.const_get(:SelectorBodyRelease, false)
      method = release.method(:apply)
      expected_path = File.expand_path(File.join(root, 'lib/selector_body_release.rb'))
      location = method.source_location
      result_class = ChiburuPrototype.const_get(:NativeRuntimeEdgeAudit, false)::Result
      validator = result_class.instance_method(:validate_for_compiler_context)
      release.equal?(ChiburuPrototype.const_get(:SelectorBodyRelease, false)) &&
        method.owner.equal?(release.singleton_class) && method.super_method.nil? &&
        method.parameters == REQUIRED_RELEASE_PARAMETERS && location &&
        File.expand_path(location.fetch(0)) == expected_path && location.fetch(1) == REQUIRED_RELEASE_LINE &&
        release.const_get(:VERSION, false) == 'selector-body-release-v140' &&
        validator.owner.equal?(result_class) && validator.source_location &&
        File.expand_path(validator.source_location.fetch(0)) == File.expand_path(File.join(root, 'lib/native_runtime_edge_audit.rb')) &&
        validator.source_location.fetch(1) == REQUIRED_AUDIT_VALIDATOR_LINE
    rescue StandardError
      false
    end
    private_class_method :release_consumer_source_bound?

    def current_audit_context?(audit, compiler_context, snapshot, root)
      audit.snapshot_sha256 == NativeRuntimeEdgeAudit.stable_digest(snapshot) &&
        audit.symbol_ids_sha256 == NativeRuntimeEdgeAudit.stable_digest(
          compiler_context.instance_variable_get(:@symbol_ids)) &&
        audit.generator_context_sha256 == NativeRuntimeEdgeAudit.generator_context_digest(compiler_context) &&
        audit.compiler_sources_sha256 == NativeRuntimeEdgeAudit.compiler_source_digest(root) &&
        audit.environment_sha256 == NativeRuntimeEdgeAudit.environment_digest
    rescue StandardError, SystemStackError
      false
    end
    private_class_method :current_audit_context?

    def closure_context_validation_matches?(closure_context, audit, compiler_context,
                                            snapshot, audit_validation)
      return false unless defined?(SelectorExecutionClosure) &&
        closure_context.instance_of?(SelectorExecutionClosure)
      return false unless closure_context.instance_variable_get(:@snapshot).equal?(snapshot) &&
        closure_context.instance_variable_get(:@compiler_context).equal?(compiler_context) &&
        closure_context.instance_variable_get(:@runtime_edge_audit).equal?(audit)
      current_validation = closure_context.instance_variable_get(:@runtime_edge_audit_validation)
      return false unless current_validation.is_a?(Hash) &&
        current_validation['attempted'] == true &&
        current_validation['validated_for_compiler_context'] == true &&
        audit_validation == current_validation

      klass = SelectorExecutionClosure
      method = klass.instance_method(REQUIRED_ROOT_METHOD)
      method.owner.equal?(klass) && method.source_location &&
        File.expand_path(method.source_location.fetch(0)) == File.expand_path(File.join('..', 'lib', 'selector_execution_closure.rb'), __dir__) &&
        closure_context.method(REQUIRED_ROOT_METHOD).owner.equal?(klass)
    rescue StandardError
      false
    end
    private_class_method :closure_context_validation_matches?

    def current_root_obligations(closure_context, audit, compiler_context, snapshot)
      return [false, nil] unless closure_context.is_a?(Object) && audit.is_a?(NativeRuntimeEdgeAudit::Result)
      obligations = audit.report.dig('direct_irep_reentry_obligations')
      return [false, nil] unless obligations.is_a?(Hash) && obligations['required_roots'].is_a?(Array)
      status = closure_context.send(:native_root_obligation_status, obligations)
      expected_roots = obligations.fetch('required_roots')
      valid = root_obligations_supported?(status, expected_roots) &&
        closure_context.instance_variable_get(:@runtime_edge_audit).equal?(audit) &&
        closure_context.instance_variable_get(:@compiler_context).equal?(compiler_context) &&
        closure_context.instance_variable_get(:@snapshot).equal?(snapshot)
      [valid, status]
    rescue StandardError, SystemStackError
      [false, nil]
    end
    private_class_method :current_root_obligations

    def root_obligations_supported?(status, expected_roots)
      return false unless status.is_a?(Hash) && status['complete'] == true && status['unresolved'] == []
      checks = status['candidate_checks']
      counts = status['candidate_root_counts']
      source_loader_state = status['source_loader_boundary_certified']
      checks.is_a?(Hash) && checks.keys.sort == ROOT_CHECKS &&
        checks.values.all? { |value| value == true } &&
        (source_loader_state == true || source_loader_state == false) &&
        counts.is_a?(Hash) && counts.keys.sort == ROOT_COUNTS &&
        counts.values.all? { |value| value.is_a?(Integer) && value >= 0 } &&
        status['entry_premises'].is_a?(Array) && status['entry_premises'].length >= 5 &&
        status['entry_premises'].all? { |value| value.is_a?(String) && !value.empty? } &&
        status['required_by_native_audit'] == expected_roots &&
        expected_roots.all? { |value| value.is_a?(String) && !value.empty? }
    rescue StandardError
      false
    end
    private_class_method :root_obligations_supported?

    def metadata_retention_obligation(root, authorized, body_state)
      {
        'status'=>authorized ?
          'SOURCE_BOUND_METADATA_MUST_REMAIN' : 'METADATA_RETENTION_UNPROVEN',
        'scope'=>SCOPE,
        'consumer'=>'SelectorBodyRelease.apply',
        'consumer_source_sha256'=>SOURCE_SHA256['lib/selector_body_release.rb'],
        'consumer_method_owner'=>'ChiburuPrototype::SelectorBodyRelease.singleton_class',
        'consumer_source_path'=>File.expand_path(File.join(root, 'lib/selector_body_release.rb')),
        'active_body_state'=>body_state,
        'must_retain'=>[
          'all static method mappings and lookup metadata',
          'all RITE descriptors, retaining zero-body slots where a body is removed',
          'all symbols and runtime name tables required by enumeration',
          'visibility, alias, and UNDEF metadata',
          'class, constant, global, class-variable, and instance-variable metadata',
          'heap identities and runtime metadata tables'
        ],
        'candidate_removed_method_mappings_are_diagnostic_only'=>true,
        'method_mapping_deletion_authorized'=>false,
        'selection_authorized'=>false,
        'retention_authorized'=>false
      }
    end
    private_class_method :metadata_retention_obligation

    def preservation_policy
      [
        'ordinary selector dispatch and application overrides remain in the closure',
        'failed-selector and method_missing edges remain in the closure',
        'REFLECTION_NAMED method/descriptor calls remain separately modeled and unknown names widen',
        'unknown send/__send__/public_send selector operands still widen to the full catalog',
        'callbacks, saved Closure/Method values, child IREPs, native re-entry and control/ensure obligations remain active',
        'world-mutating bodies, aliases, UNDEF, visibility, mixins, constants and source-loader paths retain their existing widening behavior',
        'only executable IREP body closure may use this classification; method rows and metadata remain present'
      ]
    end
    private_class_method :preservation_policy

    def denied(selector, reason)
      immutable({
        'version'=>VERSION,
        'selector'=>selector.to_s.dup,
        'scope'=>SCOPE,
        'status'=>'METADATA_ENUMERATION_GATE_DENIED',
        'authorized_for_candidate_classification'=>false,
        'conditions'=>{},
        'unresolved'=>[reason],
        'metadata_retention_obligation'=>{
          'status'=>'METADATA_RETENTION_UNPROVEN', 'scope'=>SCOPE,
          'candidate_removed_method_mappings_are_diagnostic_only'=>true,
          'method_mapping_deletion_authorized'=>false,
          'selection_authorized'=>false, 'retention_authorized'=>false
        },
        'selection_authorized'=>false,
        'retention_authorized'=>false,
        'method_mapping_deletion_authorized'=>false,
        'descriptor_deletion_authorized'=>false,
        'effect_proof'=>false
      })
    end
    private_class_method :denied

    def immutable(value)
      case value
      when Hash
        value.each { |key, item| immutable(key); immutable(item) }
      when Array
        value.each { |item| immutable(item) }
      when String
        value.freeze
      end
      value.freeze
    end
    private_class_method :immutable
  end
end
