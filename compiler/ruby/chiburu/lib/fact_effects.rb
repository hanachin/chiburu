# frozen_string_literal: true

require 'digest'
require 'set'
require_relative 'app_keyword_entry'
require_relative 'opcodes'
require_relative 'opcode_register_effects'

module ChiburuPrototype
  # A deliberately small source-bound effect vocabulary for selector facts.
  # It describes only the local effects needed around SUPER and exception
  # edges. It does not make dispatch, callback, heap, or world effects inert.
  module FactEffects
    VERSION = 'fact-effects-v1'.freeze
    MAX_LOSS_SAMPLES = 5
    FRAME_PUBLICATION_SELECTORS = %w[
      binding eval local_variable_set local_variables send __send__ public_send
      method method_missing
      instance_eval instance_exec class_eval module_eval class_exec module_exec
    ].freeze
    OPCODE_FORMATS = Chiburu::OPCODES.to_h.freeze
    SUPPORTED_OPCODES = OPCODE_FORMATS.keys.freeze

    # The profile binds the bytecode layout, active generator path, SUPER
    # emitter/runtime, catch/unwind behavior, and every continuation source
    # which can replay a suspended call. A mismatch means UNKNOWN/TOP.
    SOURCE_PINS = {
      'reference-source/mruby/src/vm.c' => 'dc5751c9f7b81331b73c9f4079bc4163f8e5ab691e67abc1160d16153d5b18af',
      'reference-source/mruby/include/mruby/opcode.h' => '49f9b5cf12b0d185df4bbce3d9195d539b7838be6ada47e875e3b2e10f5adae1',
      'lib/opcodes.rb' => 'd171430c07a9eea1a68d538418b6063a1e5bbb72e7f916b14aa1d29d4e0abe22',
      'lib/app_keyword_entry.rb' => 'f1d83bcef452692a69dd235201f3692f18f3ca53183ba71dc662b949ecd64618',
      'lib/method_entry_name_flow.rb' => '77ba4e093d4957f4ea0c24a61802de95a5eaca57dc9488ce73be23ab516d9cf2',
      'lib/generic_generator.rb' => '85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60',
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
      'lib/generic_runtime.wat' => '3c1b81662212f72e8182ac346cbb80ce37a8daad168e74da9250bd662842c42e',
      'lib/vm_object_parity.rb' => 'ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333',
      'lib/vm_object_parity.wat' => '4394c0b32b5387f5779c61d51305e7f657e4fc5112df12a3c0ede960dcffec01',
      'lib/enumerator_continuation.rb' => 'e98c7ed0556a1dc40ee082604bfba81ece44acaa4bf4e7d1361d13199f5ec914',
      'lib/enumerator_continuation.wat' => 'e6d90c5a08437711d3795dc68228e5599e727a4f01bb6eb1b787bbbe3cca465e',
      'lib/native_callback_continuation.rb' => '60208bf385d11c1c0fb789d5a2dffe280862460506bee8582b6ae23d6e11d774',
      'lib/native_callback_continuation.wat' => '4374b2bb0f68b0c8c22f033bca7cab5872530333ff7488cc9c1e72202d4a0107',
      'lib/native_hash_continuation.wat' => '4374b2bb0f68b0c8c22f033bca7cab5872530333ff7488cc9c1e72202d4a0107',
      'lib/vm_execution_ext.rb' => 'dd58a47379d31621e7a644bd92c15d018c9d88cbd3d40f9480c4b631eb7c33f5',
      'lib/vm_exception_ext.wat' => '5e317967e1dff9908c03b9acb54fe10cbee0a5adc676534a42a1432f280c3a64',
      'lib/vm_catch_ext.wat' => '5e317967e1dff9908c03b9acb54fe10cbee0a5adc676534a42a1432f280c3a64',
      'lib/closure_class_contract.rb' => '40fd95eae56a33c305587056b887029f30533cf73d7f5f6c7fc10d2d8de9f54c',
      '../capture/native_rite_runtime.rb' => '0eb5ba88fb28e3f318fcb087d412171ba45fe5ca3a0dd4112048a1e2219adeeb',
      '../capture/native_release.rb' => '98f6947a803ba9ccccc1bbfbe52f630ccf1e1d541083d9273efdf2885ddfaa96',
      'lib/host_codec_entry_contract.rb' => '7d4fea38c23cc33d86c5156a7ec54106a87003e9df4427b4d08332b87568d47c',
      'lib/native_runtime_edge_audit.rb' => '37b515f6c5d74802bf21ae70f1b0b5bd025fda33b0f72237046210903ebce0f3'
    }.sort.to_h.freeze

    Effect = Struct.new(:name, :state, :writes, :exposed_registers,
      :captured_slot_writes, :stable_registers, :may_callback, :may_raise, :may_mutate_world,
      :ruby_frame_published, :caller_frame_slot_inaccessible,
      :scope_id, :source_fingerprint, :reason, :authority, keyword_init: true) do
      def supported?
        authority.equal?(FactEffects.const_get(:EFFECT_AUTHORITY, false)) &&
          state == 'known' && name.is_a?(String) &&
          writes.is_a?(Array) && writes.all? { |register| register.is_a?(Integer) && register >= 0 } &&
          exposed_registers.is_a?(Array) && exposed_registers.all? { |register| register.is_a?(Integer) && register >= 0 } &&
          captured_slot_writes.is_a?(Array) && captured_slot_writes.all? do |scope, slot|
            scope.is_a?(Integer) && slot.is_a?(Integer) && slot >= 0
          end &&
          stable_registers.is_a?(Array) && stable_registers.all? do |register|
            register.is_a?(Integer) && register >= 0
          end && stable_registers.uniq == stable_registers &&
          [may_callback, may_raise, may_mutate_world, ruby_frame_published,
            caller_frame_slot_inaccessible].all? { |value| value == true || value == false } &&
          scope_id.is_a?(Integer) && scope_id >= 0 &&
          source_fingerprint.is_a?(String) && source_fingerprint.match?(/\A[0-9a-f]{64}\z/)
      end
    end

    Projection = Struct.new(:state, :losses, :status, keyword_init: true)

    SOURCE_PROFILE_AUTHORITY = Object.new.freeze
    EFFECT_AUTHORITY = Object.new.freeze
    private_constant :SOURCE_PROFILE_AUTHORITY, :EFFECT_AUTHORITY

    class SourceProfile
      attr_reader :source_fingerprint, :sources

      def initialize(supported:, source_fingerprint:, sources:)
        @supported = supported == true
        @source_fingerprint = source_fingerprint&.dup&.freeze
        @sources = sources.each_with_object({}) do |(path, row), copy|
          frozen_row = row.each_with_object({}) do |(key, value), fields|
            fields[key.dup.freeze] = value.is_a?(String) ? value.dup.freeze : value
          end.freeze
          copy[path.dup.freeze] = frozen_row
        end.freeze
        @authority = FactEffects.const_get(:SOURCE_PROFILE_AUTHORITY, false)
        freeze
      end

      def supported? = @supported
      def authentic? = @authority.equal?(FactEffects.const_get(:SOURCE_PROFILE_AUTHORITY, false))
      def [](key)
        {'version'=>VERSION, 'supported'=>supported?, 'source_fingerprint'=>source_fingerprint,
          'sources'=>sources, 'selection_authorized'=>false,
          'retention_authorized'=>false}[key]
      end
      def fetch(key, *fallback, &block)
        to_h.fetch(key, *fallback, &block)
      end
      def to_h
        {'version'=>VERSION, 'supported'=>supported?, 'source_fingerprint'=>source_fingerprint,
          'sources'=>sources, 'selection_authorized'=>false,
          'retention_authorized'=>false}
      end
    end

    module_function

    def source_profile(root: File.expand_path('..', __dir__))
      root = File.expand_path(root)
      observed = SOURCE_PINS.to_h do |relative, expected|
        path = File.join(root, relative)
        actual = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
        [relative, {'expected_sha256'=>expected, 'actual_sha256'=>actual,
          'matches'=>actual == expected}]
      end
      fingerprint = Digest::SHA256.hexdigest(SOURCE_PINS.to_a.flatten.join("\0"))
      SourceProfile.new(supported: observed.values.all? { |row| row['matches'] },
        source_fingerprint: fingerprint, sources: observed)
    rescue StandardError
      SourceProfile.new(supported: false, source_fingerprint: nil, sources: {})
    end

    # The issued profile is immutable and unforgeable within this process.
    # Rehash only at analysis boundaries, not once per opcode.
    def valid_source_profile?(profile)
      profile.instance_of?(SourceProfile) && profile.authentic? && profile.supported?
    rescue StandardError
      false
    end

    def verify_source_profile(profile, root: File.expand_path('..', __dir__))
      return false unless valid_source_profile?(profile)
      current = source_profile(root: root)
      current.supported? && current.source_fingerprint == profile.source_fingerprint &&
        current.sources == profile.sources
    rescue StandardError
      false
    end

    # This proves only that user code cannot write these caller-frame slots.
    # The active runtime is separately bound by NativeRuntimeEdgeAudit. The
    # suspended frame may be retained internally; source pins below bind the
    # replay path to call-result substitution plus the emitter's A-only write.
    def caller_frame_slot_inaccessible?(record:, snapshot:, setupvar_targets:,
                                        setupvar_targets_complete:, symbol_registers:,
                                        source_profile:, runtime_bound:,
                                        current_instruction: nil)
      return false unless runtime_bound == true && valid_source_profile?(source_profile)
      return false unless setupvar_targets_complete == true
      return false unless record.is_a?(Hash) && record['id'].is_a?(Integer)
      return false unless snapshot.is_a?(Hash) && symbol_registers.is_a?(Array)
      children = record['children']
      instructions = record['instructions']
      nregs = record['nregs']
      nlocals = record['nlocals']
      return false unless children.is_a?(Array) && children.empty? &&
        instructions.is_a?(Array) && !instructions.empty? &&
        nregs.is_a?(Integer) && nregs.positive? && nlocals.is_a?(Integer) &&
        nlocals.positive? && nlocals <= nregs
      entry_instruction = instructions.first
      return false unless entry_instruction.is_a?(Hash) && entry_instruction['op'] == 'ENTER' &&
        entry_instruction['pc'] == 0 && instructions.count { |row| row.is_a?(Hash) && row['op'] == 'ENTER' } == 1
      return false unless current_instruction.is_a?(Hash) && current_instruction['op'] == 'SUPER' &&
        current_instruction['pc'].is_a?(Integer) && current_instruction['pc'].positive? &&
        instructions.any? { |row| row.equal?(current_instruction) }
      return false unless valid_catch_handler_table?(record)
      return false unless symbol_registers.all? do |register|
        physical_register?(register, nregs) && register.positive? && register < nlocals
      end
      return false unless setupvar_targets.is_a?(Array) && setupvar_targets.all? do |target, writer, pc|
        target.is_a?(Array) && target.length == 2 && target.all? { |item| item.is_a?(Integer) && item >= 0 } &&
          writer.is_a?(Integer) && pc.is_a?(Integer)
      end
      # SETUPVAR B is the lexical slot index; under the pinned frame layout it
      # is the same physical index as R[B]. Reject a writer for every live
      # Symbol slot, not just the witness's R1.
      live_slots = symbol_registers.to_set
      return false if setupvar_targets.any? do |target, _writer, _pc|
        target[0] == record['id'] && live_slots.include?(target[1])
      end
      return false if record.fetch('catch_handlers').any? { |handler| handler['type'] == 1 }
      return false unless frame_snapshot_contains_no_published_frame?(snapshot)
      return false if instructions.any? do |instruction|
        !valid_instruction_shape?(instruction, nregs) ||
          frame_publication_route?(record, instruction) ||
          candidate_slot_write?(instruction, live_slots,
            entry_instruction: entry_instruction, current_instruction: current_instruction)
      end
      true
    rescue StandardError
      false
    end

    # SUPER may call arbitrary Ruby/native code, invoke callbacks, change the
    # method world, mutate exposed heap values, and raise. Its only caller
    # register write is A after a normal result. Caller-frame slot access and
    # actual runtime source binding are mandatory premises.
    def super_effect(record:, instruction:, source_profile:, runtime_bound:,
                     caller_frame_slot_inaccessible:, stable_registers:,
                     captured_slot_writes: [])
      return unknown('unknown_effect') unless runtime_bound == true &&
        valid_source_profile?(source_profile) && caller_frame_slot_inaccessible == true
      return unknown('malformed_operand') unless valid_super_operands?(record, instruction)
      return unknown('malformed_effect') unless valid_captured_slot_writes?(captured_slot_writes)
      return unknown('unknown_effect') unless valid_stable_registers?(stable_registers, record)

      destination, encoded = instruction.fetch('args')
      call = AppKeywordEntry.decode_call(encoded)
      positional_slots = call[:packed_positional] ? 1 : call[:positional_count]
      keyword_slots = call[:packed_keywords] ? 1 : call[:keyword_count] * 2
      block_register = destination + positional_slots + keyword_slots + 1
      Effect.new(name: 'SUPER', state: 'known', writes: [destination].freeze,
        exposed_registers: ((destination + 1)..block_register).to_a.freeze,
        captured_slot_writes: captured_slot_writes.map(&:freeze).freeze,
        stable_registers: stable_registers.dup.freeze,
        authority: const_get(:EFFECT_AUTHORITY, false),
        may_callback: true, may_raise: true, may_mutate_world: true,
        ruby_frame_published: false, caller_frame_slot_inaccessible: true,
        scope_id: record.fetch('id'),
        source_fingerprint: source_profile.fetch('source_fingerprint'), reason: nil).freeze
    rescue StandardError
      unknown('malformed_operand')
    end

    # These four opcodes are locally bounded and non-raising in the pinned
    # runtime. The exact shapes matter: malformed operands are never treated
    # as a proof that an exception edge is impossible.
    def nonraising_local_opcode?(record:, instruction:, source_profile:, runtime_bound:)
      return false unless runtime_bound == true && valid_source_profile?(source_profile)
      local_effect = OpcodeRegisterEffects.describe(record, instruction)
      return false unless local_effect.local_normal? && local_effect.may_raise == false
      return false unless record.is_a?(Hash) && instruction.is_a?(Hash) &&
        !instruction.key?('core_operation') && !instruction.key?('core_fixed')
      args = instruction['args']
      nregs = record['nregs']
      return false unless nregs.is_a?(Integer) && nregs.positive? && args.is_a?(Array)
      case instruction['op']
      when 'NOP'
        args.empty?
      when 'MOVE'
        args.length == 2 && physical_register?(args[0], nregs) && physical_register?(args[1], nregs)
      when 'LOADNIL'
        args.length == 1 && physical_register?(args[0], nregs)
      when 'LOADSYM'
        symbols = record['symbols']
        args.length == 2 && physical_register?(args[0], nregs) &&
          symbols.is_a?(Array) && args[1].is_a?(Integer) &&
          args[1] >= 0 && args[1] < symbols.length && symbols[args[1]].is_a?(String)
      when 'GETUPVAR'
        args.length == 3 && physical_register?(args[0], nregs) &&
          args[1].is_a?(Integer) && args[1].between?(0, 255) &&
          args[2].is_a?(Integer) && args[2].between?(0, 255)
      else
        false
      end
    rescue StandardError
      false
    end

    # Applies only facts that the caller explicitly identifies as immutable
    # Symbol facts. Exposed caller registers are killed because the native
    # argument-vector ABI is not assumed to be read-only here.
    def apply_normal(state:, effect:, symbol_fact:)
      return top_projection(state, 'unknown_effect') unless usable_effect?(effect)
      output = {}
      losses = []
      state.each do |register, fact|
        if effect.writes.include?(register)
          losses << loss(register, fact_domain(fact), 'register_write')
        elsif effect.exposed_registers.include?(register)
          losses << loss(register, fact_domain(fact), 'argument_register_exposed')
        elsif effect.captured_slot_writes.include?([effect.scope_id, register])
          losses << loss(register, fact_domain(fact), 'captured_slot_callback')
        elsif effect.stable_registers.include?(register) && symbol_fact.call(fact)
          output[register] = fact
        elsif symbol_fact.call(fact)
          losses << loss(register, fact_domain(fact), 'unproven_register')
        elsif effect.may_callback == true
          losses << loss(register, fact_domain(fact), 'heap_contents_exposed')
        else
          losses << loss(register, fact_domain(fact), 'unsupported_fact_domain')
        end
      end
      Projection.new(state: output, losses: losses, status: 'projected').freeze
    rescue StandardError
      top_projection(state, 'unknown_effect')
    end

    # Exceptional projection is a subset of entry facts that remain identical
    # in the computed normal post-state. A normal-only return value at A is
    # therefore never invented on an exception edge.
    def exceptional_state(input:, post_state:, effect:, symbol_fact:)
      return Projection.new(state: nil, losses: [], status: 'no_exception').freeze if
        effect.is_a?(Effect) && effect.supported? && effect.may_raise == false
      unless usable_effect?(effect) && effect.may_raise == true
        return top_projection(input, 'unknown_effect')
      end
      result = {}
      losses = []
      input.each do |register, fact|
        next unless symbol_fact.call(fact)
        unless effect.stable_registers.include?(register)
          losses << loss(register, 'immutable_symbol_names', 'unproven_register')
          next
        end
        if effect.writes.include?(register)
          losses << loss(register, 'immutable_symbol_names', 'register_write')
        elsif effect.exposed_registers.include?(register)
          losses << loss(register, 'immutable_symbol_names', 'argument_register_exposed')
        elsif effect.captured_slot_writes.include?([effect.scope_id, register])
          losses << loss(register, 'immutable_symbol_names', 'captured_slot_callback')
        elsif post_state.is_a?(Hash) && post_state[register].equal?(fact)
          result[register] = fact
        else
          losses << loss(register, 'immutable_symbol_names', 'not_in_post_write_state')
        end
      end
      Projection.new(state: result, losses: losses, status: 'projected').freeze
    rescue StandardError
      top_projection(input, 'unknown_effect')
    end

    # Catch/ensure metadata is a control-flow contract, not optional hints.
    # Only normalized RITE boundaries with known handler kinds are accepted.
    def valid_catch_handler_table?(record)
      return false unless record.is_a?(Hash) && record['instructions'].is_a?(Array) &&
        record['catch_handlers'].is_a?(Array) && record['ilen'].is_a?(Integer) &&
        record['ilen'] >= 0
      instructions = record['instructions']
      pcs = instructions.map { |instruction| instruction.is_a?(Hash) ? instruction['pc'] : nil }
      return false unless pcs.all? { |pc| pc.is_a?(Integer) && pc >= 0 && pc < record['ilen'] } &&
        pcs.uniq.length == pcs.length
      boundaries = (pcs + [record['ilen']]).to_set
      record['catch_handlers'].all? do |handler|
        handler.is_a?(Hash) && handler.keys.to_set == %w[type begin end target].to_set &&
          [0, 1].include?(handler['type']) &&
          handler['begin'].is_a?(Integer) && handler['end'].is_a?(Integer) &&
          handler['target'].is_a?(Integer) && handler['begin'] < handler['end'] &&
          pcs.include?(handler['begin']) && boundaries.include?(handler['end']) &&
          pcs.include?(handler['target'])
      end
    rescue StandardError
      false
    end

    def unknown_effect(reason = 'unknown_effect')
      unknown(reason)
    end

    def bounded_loss_summary(events)
      rows = events.is_a?(Array) ? events : []
      counts = Hash.new(0)
      samples = []
      rows.each do |row|
        next unless row.is_a?(Hash)
        reason = row['reason'].is_a?(String) ? row['reason'] : 'unknown_effect'
        domain = row['fact_domain'].is_a?(String) ? row['fact_domain'] : 'unknown'
        counts[[domain, reason]] += 1
        samples << row.slice('site', 'opcode', 'fact_domain', 'reason') if samples.length < MAX_LOSS_SAMPLES
      end
      {'loss_count'=>rows.length, 'counts'=>counts.sort_by { |(domain, reason), _| [domain, reason] }.map do |(domain, reason), count|
        {'fact_domain'=>domain, 'reason'=>reason, 'count'=>count}
      end, 'samples'=>samples, 'selection_authorized'=>false, 'retention_authorized'=>false}
    rescue StandardError
      {'loss_count'=>0, 'counts'=>[], 'samples'=>[], 'reason'=>'loss summary unavailable',
        'selection_authorized'=>false, 'retention_authorized'=>false}
    end

    def unknown(reason)
      Effect.new(name: 'UNKNOWN', state: 'unknown', writes: nil,
        exposed_registers: nil, captured_slot_writes: nil,
        stable_registers: nil,
        may_callback: nil, may_raise: nil, may_mutate_world: nil,
        ruby_frame_published: nil, caller_frame_slot_inaccessible: false,
        scope_id: nil,
        source_fingerprint: nil, reason: reason, authority: nil).freeze
    end
    private_class_method :unknown

    def valid_super_operands?(record, instruction)
      return false unless record.is_a?(Hash) && instruction.is_a?(Hash) &&
        instruction['op'] == 'SUPER' && !instruction.key?('core_operation')
      args = instruction['args']
      nregs = record['nregs']
      return false unless args.is_a?(Array) && args.length == 2 &&
        nregs.is_a?(Integer) && nregs.positive?
      destination, encoded = args
      return false unless physical_register?(destination, nregs) &&
        encoded.is_a?(Integer) && encoded.between?(0, 0xff)
      call = AppKeywordEntry.decode_call(encoded)
      positional_slots = call[:packed_positional] ? 1 : call[:positional_count]
      keyword_slots = call[:packed_keywords] ? 1 : call[:keyword_count] * 2
      block_register = destination + positional_slots + keyword_slots + 1
      physical_register?(destination + 1, nregs) && physical_register?(block_register, nregs)
    rescue StandardError
      false
    end
    private_class_method :valid_super_operands?

    def frame_snapshot_contains_no_published_frame?(snapshot)
      objects = snapshot['objects']
      return false unless objects.is_a?(Array)
      objects.none? do |object|
        object.is_a?(Hash) && %w[Frame CallFrame Binding].include?(object['kind'])
      end
    end
    private_class_method :frame_snapshot_contains_no_published_frame?

    def valid_instruction_shape?(instruction, nregs)
      format = instruction.is_a?(Hash) && OPCODE_FORMATS[instruction['op']]
      instruction.is_a?(Hash) && instruction['pc'].is_a?(Integer) &&
        instruction['pc'] >= 0 && instruction['op'].is_a?(String) &&
        SUPPORTED_OPCODES.include?(instruction['op']) &&
        instruction['args'].is_a?(Array) && !instruction.key?('core_operation') &&
        !instruction.key?('core_fixed') &&
        instruction['args'].length == (format == 'Z' ? 0 : format&.length) &&
        instruction['args'].all? { |value| value.is_a?(Integer) && value >= 0 }
    rescue StandardError
      false
    end
    private_class_method :valid_instruction_shape?

    def frame_publication_route?(record, instruction)
      op = instruction['op']
      return true if %w[BLOCK LAMBDA METHOD EXEC].include?(op)
      return false unless %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(op)
      args = instruction['args']
      expected = %w[SEND0 SSEND0].include?(op) ? 2 : 3
      return true unless args.length == expected && physical_register?(args[0], record['nregs'])
      symbols = record['symbols']
      return true unless symbols.is_a?(Array) && args[1].is_a?(Integer) &&
        args[1] >= 0 && args[1] < symbols.length && symbols[args[1]].is_a?(String)
      FRAME_PUBLICATION_SELECTORS.include?(symbols[args[1]])
    rescue StandardError
      true
    end
    private_class_method :frame_publication_route?

    def candidate_slot_write?(instruction, slots, entry_instruction: nil, current_instruction: nil)
      return false if slots.empty? || instruction.equal?(entry_instruction)
      # SUPER's result register is an explicit, source-bound normal-path write
      # represented in Effect#writes; its exceptional path skips that write.
      return false if instruction.equal?(current_instruction) && instruction['op'] == 'SUPER'
      args = instruction['args']
      return true unless args.is_a?(Array)
      if instruction['op'] == 'ARGARY'
        base = args[0]
        return true unless base.is_a?(Integer)
        return slots.any? { |slot| (base..(base + 2)).cover?(slot) }
      end
      # Generic RITE ops conventionally write A. RESCUE's result is operand B
      # in this pinned emitter; the other argument is only inspected as a
      # conservative possible A destination. This is a deny-only census.
      destinations = instruction['op'] == 'RESCUE' ? [1] : [0]
      destinations.any? { |position| slots.include?(args[position]) }
    rescue StandardError
      true
    end
    private_class_method :candidate_slot_write?

    def valid_captured_slot_writes?(writes)
      writes.is_a?(Array) && writes.all? do |row|
        row.is_a?(Array) && row.length == 2 && row[0].is_a?(Integer) &&
          row[1].is_a?(Integer) && row[1] >= 0
      end
    end
    private_class_method :valid_captured_slot_writes?

    def valid_stable_registers?(registers, record)
      nlocals = record.is_a?(Hash) && record['nlocals']
      nregs = record.is_a?(Hash) && record['nregs']
      registers.is_a?(Array) && !registers.empty? &&
        nlocals.is_a?(Integer) && nregs.is_a?(Integer) && nlocals.positive? && nlocals <= nregs &&
        registers.all? { |register| physical_register?(register, nregs) && register.positive? && register < nlocals } &&
        registers.uniq == registers
    rescue StandardError
      false
    end
    private_class_method :valid_stable_registers?

    def usable_effect?(effect)
      effect.is_a?(Effect) && effect.supported? &&
        effect.ruby_frame_published == false &&
        effect.caller_frame_slot_inaccessible == true
    end
    private_class_method :usable_effect?

    def top_projection(state, reason)
      Projection.new(state: {}, losses: losses_for(state, reason), status: 'top').freeze
    end
    private_class_method :top_projection

    def losses_for(state, reason)
      return [] unless state.is_a?(Hash)
      state.map { |register, fact| loss(register, fact_domain(fact), reason) }
    end
    private_class_method :losses_for

    def fact_domain(fact)
      return 'immutable_symbol_names' if fact.class.name == 'ChiburuPrototype::MethodEntryNameFlow::SymbolNameSet'
      return 'mutable_string_names' if fact.is_a?(Set)
      fact.class.name.to_s.split('::').last
    rescue StandardError
      'unknown'
    end
    private_class_method :fact_domain

    def loss(register, domain, reason)
      {'register'=>register, 'fact_domain'=>domain, 'reason'=>reason}
    end
    private_class_method :loss

    def physical_register?(register, nregs)
      register.is_a?(Integer) && register >= 0 && register < nregs
    end
    private_class_method :physical_register?
  end
end
