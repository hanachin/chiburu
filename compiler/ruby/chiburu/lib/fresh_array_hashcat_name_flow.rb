# frozen_string_literal: true

require 'digest'
require 'set'
require_relative 'opcodes'
require_relative 'fact_effects'

module ChiburuPrototype
  # A narrow intraprocedural proof that a fresh local Array carrying a
  # Symbol-name prefix stays private through one HASHCAT operation. The
  # caller still authenticates the name fact and source profile; this helper
  # grants no selection, retention, or deletion authority.
  module FreshArrayHashcatNameFlow
    VERSION = 'fresh-array-hashcat-name-flow-v192'.freeze

    SOURCE_PINS = {
      'lib/array_completion_runtime.rb' => '1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881',
      'lib/array_completion_runtime.wat' => 'c0b0c9776233df37c87c3802899cd417445274ca07d4f08e83e4ad8fdc811531',
      'lib/generic_hash_runtime.wat' => '736c5d67b83e78b5290740f31217ce1428e2ea5c0c761296b01986fac16c51ba',
      'lib/hash_core_storage.wat' => '06366ef39758f0e8c17c2c00206f83c6214d36a76edc5d6fa30f5edf3633f120',
      'lib/hash_key_runtime.wat' => 'f6bcf812942b58df577e9e593589143d3f4d10a103c0a2187f5fc46a982f5a42',
      'lib/generic_generator.rb' => '85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60',
      'lib/lexical_super_runtime.rb' => '1a704f98469de8cf81679316bef73acd66be79668d809b02baa78d2e6784aad1',
      'lib/native_value_runtime.rb' => '2cadafdcb3dc5f2d3f9e5fbebda1d456e7d6f42d7df6393fb35f6a8dc64684c3',
      'lib/vm_execution_ext.rb' => 'dd58a47379d31621e7a644bd92c15d018c9d88cbd3d40f9480c4b631eb7c33f5',
      'lib/vm_object_parity.rb' => 'ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333',
      'lib/wat_generator.rb' => '8377c5e4f70e798c32a635175139c29635783727d25ef1b883941148e8837797',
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
      'lib/opcodes.rb' => 'd171430c07a9eea1a68d538418b6063a1e5bbb72e7f916b14aa1d29d4e0abe22'
    }.sort.to_h.freeze

    BRANCH_OPS = %w[JMP JMPIF JMPNOT JMPNIL JMPUW].to_set.freeze
    TERMINAL_OPS = %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK].to_set.freeze
    RAISING_OR_HANDLER_OPS = %w[RAISEIF EXCEPT RESCUE].to_set.freeze
    CALLBACK_ARRAY_KIND_OPS = %w[STRCAT HASHCAT SETIDX GETIDX GETIDX0].to_set.freeze
    LEGACY_CONTROL_FLOW_OPS = %w[JMP JMPIF JMPNOT JMPNIL JMPUW EXCEPT RESCUE].to_set.freeze
    LEGACY_TERMINAL_OPS = %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP RAISEIF].to_set.freeze
    FRAME_PUBLICATION_OPS = %w[BLOCK LAMBDA METHOD EXEC].to_set.freeze
    SEND_OPS = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].to_set.freeze
    MAX_DESCENDANTS = 4096
    MAX_TOTAL_INSTRUCTIONS = 65_536

    module_function

    # The wider proof is used only when the call site has independently
    # supplied a source-bound FactEffects runtime condition. `records` must be
    # the complete IREP index when the root has children; without it, closure
    # capture safety cannot be established and the proof refuses.
    #
    # Result is a frozen, symbol-keyed Hash:
    #   {supported:, preserved_registers:, producer_pc:, reason:}
    def prove(record:, instruction:, register:, token:, records: nil, snapshot: nil,
              expanded_runtime_bound: false)
      legacy = prove_legacy(record: record, instruction: instruction,
        register: register, token: token)
      if legacy[:supported]
        nlocals = record['nlocals']
        live_local_alias = legacy[:preserved_registers].any? do |reg|
          nlocals.is_a?(Integer) && reg < nlocals
        end
        if live_local_alias
          index = unique_instruction_index(record['instructions'], instruction)
          prefix = index ? record['instructions'][0..index] : []
          if prefix.any? { |row| frame_publication_route?(record, row) }
            return freeze_result(supported: false, preserved_registers: [],
              producer_pc: legacy[:producer_pc], reason: 'frame-publication route can expose a live local alias')
          end
        end
        return legacy
      end
      return legacy if expanded_runtime_bound != true

      instructions = record.is_a?(Hash) ? record['instructions'] : nil
      needs_scoped_proof = record.is_a?(Hash) &&
        (record['children'].is_a?(Array) && !record['children'].empty? ||
         instructions.is_a?(Array) && instructions.any? do |row|
           row.is_a?(Hash) && (LEGACY_CONTROL_FLOW_OPS.include?(row['op']) ||
             LEGACY_TERMINAL_OPS.include?(row['op']))
         end || record['catch_handlers'].is_a?(Array) && !record['catch_handlers'].empty?)
      return legacy unless needs_scoped_proof

      prove_scoped(record: record, instruction: instruction, register: register,
        token: token, records: records, snapshot: snapshot,
        expanded_runtime_bound: true)
    rescue StandardError => error
      freeze_result(supported: false, preserved_registers: [], producer_pc: nil,
        reason: "proof refused: #{error.class}")
    end

    # Prove that a callback-capable instruction preserves the physical Array
    # object held in an existing register on its normal-success edge. This
    # carries no information about Array contents: callers must downgrade an
    # ArrayNamePrefix to ArrayKindFact and discard every scalar/name fact.
    #
    # The active pinned emitters for STRCAT and HASHCAT can only write the
    # destination register A after their callback/effect path succeeds. The
    # complete descendant census rules out a captured SETUPVAR to any alias
    # slot. `candidate_registers` must contain every live alias for the same
    # Array identity so the caller can retain the matching facts together.
    # `source_profile` is the cached, source-authenticated local profile; the
    # caller separately binds the active emitter and FactEffects profiles.
    # Index reads/writes retain only caller locals preceding their call area;
    # neither the indexed result nor any collection contents are inferred.
    def prove_callback_array_kind(**options)
      prove_callback_reference_slot(**options)
    end

    # The underlying proof concerns the physical reference slot, not Array
    # elements or heap contents. It also applies to a known ClassRef slot.
    # Each caller retains only the value properties its own domain proves.
    def prove_callback_reference_slot(record:, instruction:, register:, records: nil,
                                  snapshot: nil, expanded_runtime_bound: false,
                                  candidate_registers: nil, source_profile: nil)
      refusal = lambda do |reason|
        freeze_result(supported: false, preserved_registers: [],
          producer_pc: nil, reason: reason)
      end

      return refusal.call('callback Array-kind proof requires the source-bound runtime condition') unless
        expanded_runtime_bound == true
      return refusal.call('callback Array-kind source profile is missing or invalid') unless
        valid_source_profile?(source_profile)
      unless record.is_a?(Hash) && instruction.is_a?(Hash) &&
          CALLBACK_ARRAY_KIND_OPS.include?(instruction['op']) &&
          !instruction.key?('core_operation') && !instruction.key?('core_fixed')
        return refusal.call('expected a normalized STRCAT or HASHCAT or index instruction')
      end
      return refusal.call('snapshot does not prove absence of published frames') unless
        snapshot_without_published_frame?(snapshot)

      reason = validate_record_stream(record, require_entry: true)
      return refusal.call(reason) if reason
      args = instruction['args']
      nregs = record['nregs']
      nlocals = record['nlocals']
      fixed_zero_index = instruction['op'] == 'GETIDX0'
      return refusal.call('malformed callback Array-kind operand shape') unless
        args.is_a?(Array) && args.length == (fixed_zero_index ? 2 : 1) &&
        physical_register?(args[0], nregs) &&
        physical_register?(fixed_zero_index ? args[1] : args[0] + 1, nregs)
      unless register.is_a?(Integer) && physical_register?(register, nregs)
        return refusal.call('candidate Array register is outside physical registers')
      end
      target = args[0]
      return refusal.call('callback instruction writes the candidate Array register') if register == target
      index_write = instruction['op'] == 'SETIDX'
      indexed = %w[SETIDX GETIDX GETIDX0].include?(instruction['op'])
      if index_write
        return refusal.call('SETIDX assigned-value register is outside physical registers') unless
          physical_register?(target + 2, nregs)
      end
      if indexed
        # The outgoing call area may be reused. Only a caller local before A
        # survives; A itself is replaced by the assignment result. An alias
        # in A does not replace the earlier local's reference to the Array.
        return refusal.call('index candidate must precede the outgoing call area in caller locals') unless
          register < target && register < nlocals
      end

      unless candidate_registers.is_a?(Array) && !candidate_registers.empty? &&
          candidate_registers.all? { |slot|
          physical_register?(slot, nregs)
        } && candidate_registers.uniq.length == candidate_registers.length &&
          candidate_registers.include?(register)
        return refusal.call('candidate Array alias register set is malformed')
      end
      return refusal.call('callback instruction writes a candidate Array alias') if
        !indexed && candidate_registers.include?(target)

      instructions = record['instructions']
      current_index = unique_instruction_index(instructions, instruction)
      return refusal.call('callback instruction is not unique in the record') unless current_index
      cfg, reason = build_cfg(record)
      return refusal.call(reason) if reason
      return refusal.call('callback instruction is unreachable from the leading ENTER') unless
        reachable_from(cfg[:edges], 0).include?(current_index)

      descendants, reason = descendant_records(record, records)
      return refusal.call(reason) if reason
      reason = callback_kind_capture_conflict(record, descendants, candidate_registers)
      return refusal.call(reason) if reason

      if candidate_registers.any? { |slot| slot < nlocals }
        prefix = instructions[0..current_index]
        return refusal.call('frame-publication route can expose a live local Array alias') if
          prefix.any? { |row| frame_publication_route?(record, row) }
        return refusal.call('descendant frame-publication route can expose a live local Array alias') if
          descendants.any? do |child, _depth|
            child['instructions'].any? do |row|
              frame_publication_route?(child, row, include_closure_ops: true)
            end
          end
      end

      freeze_result(supported: true, preserved_registers: [register],
        producer_pc: nil, reason: nil)
    rescue StandardError => error
      freeze_result(supported: false, preserved_registers: [], producer_pc: nil,
        reason: "callback Array-kind proof refused: #{error.class}")
    end

    def prove_scoped(record:, instruction:, register:, token:, records:, snapshot:,
                     expanded_runtime_bound:)
      refusal = lambda do |reason, producer_pc = nil|
        freeze_result(supported: false, preserved_registers: [],
          producer_pc: producer_pc, reason: reason)
      end

      unless record.is_a?(Hash) && instruction.is_a?(Hash) &&
          instruction['op'] == 'HASHCAT' && !instruction.key?('core_operation') &&
          !instruction.key?('core_fixed')
        return refusal.call('expected a normalized HASHCAT instruction')
      end

      return refusal.call('snapshot does not prove absence of published frames') unless
        snapshot_without_published_frame?(snapshot)

      reason = validate_record_stream(record, require_entry: true)
      return refusal.call(reason) if reason

      nregs = record['nregs']
      nlocals = record['nlocals']
      args = instruction['args']
      return refusal.call('malformed HASHCAT operand shape') unless args.is_a?(Array) && args.length == 1
      target = args[0]
      unless physical_register?(target, nregs) && physical_register?(target + 1, nregs)
        return refusal.call('HASHCAT target or RHS is outside physical registers')
      end
      unless register.is_a?(Integer) && physical_register?(register, nregs)
        return refusal.call('candidate register is outside physical registers')
      end

      instructions = record['instructions']
      current_index = unique_instruction_index(instructions, instruction)
      return refusal.call('HASHCAT is not a unique instruction in this record') unless current_index

      producer_pc = token_producer_pc(record, token)
      return refusal.call('candidate token is not bound to this record') unless producer_pc
      pcs = instructions.map { |row| row['pc'] }
      producer_index = pcs.index(producer_pc)
      unless producer_index && producer_index < current_index
        return refusal.call('candidate producer is absent or does not precede HASHCAT', producer_pc)
      end

      producer = instructions[producer_index]
      producer_args = producer['args']
      unless %w[ARRAY ARRAY2 ARYCAT].include?(producer['op']) &&
          valid_array_producer?(producer, nregs)
        return refusal.call('candidate token does not name a valid fresh Array producer', producer_pc)
      end

      cfg, reason = build_cfg(record)
      return refusal.call(reason, producer_pc) if reason

      reachable = reachable_from(cfg[:edges], 0)
      return refusal.call('HASHCAT is unreachable from the leading ENTER', producer_pc) unless
        reachable.include?(current_index)
      return refusal.call('fresh Array producer is unreachable from the leading ENTER', producer_pc) unless
        reachable.include?(producer_index)
      unless reachable_from(cfg[:edges], producer_index).include?(current_index)
        return refusal.call('fresh Array producer cannot reach HASHCAT', producer_pc)
      end
      if reachable_without?(cfg[:edges], 0, producer_index, current_index)
        return refusal.call('a control-flow path reaches HASHCAT without the fresh Array producer', producer_pc)
      end

      corridor = reachable_from(cfg[:edges], producer_index) &
        can_reach(cfg[:edges], current_index)
      expected_corridor = (producer_index..current_index).to_set
      return refusal.call('producer-to-HASHCAT corridor is not a single CFG path', producer_pc) unless
        corridor == expected_corridor

      if corridor.any? { |index|
          row = instructions[index]
          BRANCH_OPS.include?(row['op']) || TERMINAL_OPS.include?(row['op']) ||
            RAISING_OR_HANDLER_OPS.include?(row['op'])
        }
        return refusal.call('branch, raise, or handler operation occurs in the producer-to-HASHCAT corridor', producer_pc)
      end

      if cfg[:handlers].any? do |handler|
          corridor.any? do |index|
            pc = instructions[index]['pc']
            pc >= handler['begin'] && pc < handler['end']
          end
        end
        return refusal.call('catch or ensure range overlaps the producer-to-HASHCAT corridor', producer_pc)
      end

      expanded = !record['children'].empty? ||
        instructions[0..current_index].any? { |row| BRANCH_OPS.include?(row['op']) } ||
        cfg[:handlers].any? { |handler| handler['begin'] <= instruction['pc'] }
      if expanded && expanded_runtime_bound != true
        return refusal.call('scoped CFG/capture proof requires the source-bound FactEffects runtime condition', producer_pc)
      end

      root_token = fresh_token(record['id'], producer_pc)
      producer_register = producer_args.fetch(0)
      aliases = {producer_register=>root_token}
      (producer_index + 1...current_index).each do |index|
        row = instructions[index]
        case row['op']
        when 'NOP'
          return refusal.call('malformed NOP operands', producer_pc) unless row['args'] == []
        when 'MOVE'
          row_args = row['args']
          return refusal.call('malformed MOVE operands', producer_pc) unless valid_move?(row_args, nregs)
          destination, source = row_args
          source_token = aliases[source]
          aliases.delete(destination)
          aliases[destination] = source_token if source_token
        when 'HASH'
          valid, destination, count = decode_hash(row['args'], nregs)
          return refusal.call('malformed HASH operands', producer_pc) unless valid
          return refusal.call('nonempty HASH may invoke callbacks', producer_pc) unless count.zero?
          aliases.delete(destination)
        else
          return refusal.call("unsupported instruction between Array producer and HASHCAT: #{row['op']}", producer_pc)
        end
      end

      unless aliases[register] == root_token
        return refusal.call('candidate Array alias was overwritten before HASHCAT', producer_pc)
      end
      if aliases[target] == root_token || aliases[target + 1] == root_token
        return refusal.call('HASHCAT receives the candidate Array as target or RHS', producer_pc)
      end

      preserved = aliases.filter_map { |reg, value| reg if value == root_token }.sort
      descendants, reason = descendant_records(record, records)
      return refusal.call(reason, producer_pc) if reason
      reason = capture_census_conflict(record, descendants, preserved)
      return refusal.call(reason, producer_pc) if reason

      # Binding/eval-style routes can publish lexical locals before the fresh
      # producer exists. Reject those routes whenever a live alias occupies a
      # local slot. Temporary slots are still checked against every explicit
      # upvar operand; source-bound runtime premises cover dynamic local access.
      if preserved.any? { |reg| reg < nlocals }
        prefix = instructions[0..current_index]
        return refusal.call('frame-publication route can expose a live local alias', producer_pc) if
          prefix.any? { |row| frame_publication_route?(record, row) }
        return refusal.call('descendant frame-publication route can expose a live local alias', producer_pc) if
          descendants.any? do |child, _depth|
            child['instructions'].any? do |row|
              frame_publication_route?(child, row, include_closure_ops: true)
            end
          end
      end

      freeze_result(supported: true, preserved_registers: preserved,
        producer_pc: producer_pc, reason: nil)
    rescue StandardError => error
      freeze_result(supported: false, preserved_registers: [], producer_pc: nil,
        reason: "proof refused: #{error.class}")
    end
    private_class_method :prove_scoped

    def snapshot_without_published_frame?(snapshot)
      objects = snapshot.is_a?(Hash) && snapshot['objects']
      objects.is_a?(Array) && objects.all? do |object|
        object.is_a?(Hash) && !%w[Frame CallFrame Binding].include?(object['kind'])
      end
    rescue StandardError
      false
    end
    private_class_method :snapshot_without_published_frame?

    # Preserve the v145 behavior for callers that have not established the
    # additional FactEffects runtime/source premises. The expanded CFG/capture
    # path is only reachable through `expanded_runtime_bound: true`.
    def prove_legacy(record:, instruction:, register:, token:)
      refusal = lambda do |reason, producer_pc = nil|
        freeze_result(supported: false, preserved_registers: [],
          producer_pc: producer_pc, reason: reason)
      end

      unless record.is_a?(Hash) && instruction.is_a?(Hash) &&
          instruction['op'] == 'HASHCAT' && !instruction.key?('core_operation')
        return refusal.call('expected a normalized HASHCAT instruction')
      end

      args = instruction['args']
      return refusal.call('malformed HASHCAT operand shape') unless args.is_a?(Array) && args.length == 1

      nregs = record['nregs']
      nlocals = record['nlocals']
      unless nregs.is_a?(Integer) && nregs.positive? && nlocals.is_a?(Integer) &&
          nlocals.positive? && nlocals <= nregs
        return refusal.call('malformed register layout')
      end

      target = args[0]
      unless physical_register?(target, nregs) && physical_register?(target + 1, nregs)
        return refusal.call('HASHCAT target or RHS is outside physical registers')
      end
      unless register.is_a?(Integer) && physical_register?(register, nregs)
        return refusal.call('candidate register is outside physical registers')
      end

      instructions = record['instructions']
      return refusal.call('missing instruction stream') unless instructions.is_a?(Array) && !instructions.empty?
      return refusal.call('closures can capture the candidate Array') unless record['children'] == []
      return refusal.call('exception handlers can merge escaped aliases') unless record['catch_handlers'] == []
      return refusal.call('control flow prevents a straight-line proof') if
        instructions.any? { |row| !row.is_a?(Hash) || LEGACY_CONTROL_FLOW_OPS.include?(row['op']) }

      pcs = instructions.map { |row| row['pc'] }
      unless pcs.all? { |pc| pc.is_a?(Integer) && pc >= 0 } &&
          pcs.uniq.length == pcs.length && pcs.each_cons(2).all? { |left, right| left < right }
        return refusal.call('malformed or non-monotonic instruction PCs')
      end

      current_index = unique_instruction_index(instructions, instruction)
      return refusal.call('HASHCAT is not a unique instruction in this record') unless current_index
      current_pc = instructions[current_index]['pc']
      return refusal.call('terminal instruction can prevent HASHCAT from being reached') if
        instructions[0..current_index].any? { |row| LEGACY_TERMINAL_OPS.include?(row['op']) }

      entries = instructions.each_with_index.select { |row, _index| row['op'] == 'ENTER' }
      unless entries.length == 1 && entries.first[1].zero? &&
          valid_entry_without_optionals?(entries.first[0])
        return refusal.call('one leading ENTER with no optional-argument branch is required')
      end

      producer_pc = token_producer_pc(record, token)
      return refusal.call('candidate token is not bound to this record') unless producer_pc
      producer_index = pcs.index(producer_pc)
      unless producer_index && producer_index < current_index
        return refusal.call('candidate producer is absent or does not precede HASHCAT', producer_pc)
      end

      producer = instructions[producer_index]
      producer_args = producer['args']
      unless producer['op'] == 'ARRAY' || producer['op'] == 'ARRAY2' || producer['op'] == 'ARYCAT'
        return refusal.call('candidate token does not name an Array producer', producer_pc)
      end
      unless valid_array_producer?(producer, nregs)
        return refusal.call('malformed candidate Array producer', producer_pc)
      end

      source_register = producer_args.fetch(0)
      expected_token = fresh_token(record['id'], producer_pc)
      aliases = {source_register=>expected_token}

      (producer_index + 1...current_index).each do |index|
        row = instructions[index]
        case row['op']
        when 'NOP'
          return refusal.call('malformed NOP operands', producer_pc) unless row['args'] == []
        when 'MOVE'
          row_args = row['args']
          return refusal.call('malformed MOVE operands', producer_pc) unless valid_move?(row_args, nregs)
          destination, source = row_args
          source_token = aliases[source]
          aliases.delete(destination)
          aliases[destination] = source_token if source_token
        when 'HASH'
          valid, destination, count = decode_hash(row['args'], nregs)
          return refusal.call('malformed HASH operands', producer_pc) unless valid
          return refusal.call('nonempty HASH may invoke callbacks', producer_pc) unless count.zero?
          aliases.delete(destination)
        else
          return refusal.call("unsupported instruction between Array producer and HASHCAT: #{row['op']}", producer_pc)
        end
      end

      unless aliases[register] == expected_token
        return refusal.call('candidate Array alias was overwritten before HASHCAT', producer_pc)
      end
      if aliases[target] == expected_token || aliases[target + 1] == expected_token
        return refusal.call('HASHCAT receives the candidate Array as target or RHS', producer_pc)
      end

      preserved = aliases.filter_map { |reg, value| reg if value == expected_token }.sort
      freeze_result(supported: true, preserved_registers: preserved,
        producer_pc: producer_pc, reason: nil)
    rescue StandardError => error
      freeze_result(supported: false, preserved_registers: [], producer_pc: nil,
        reason: "proof refused: #{error.class}")
    end
    private_class_method :prove_legacy

    # Recompute the exact helper-local source profile on demand. Constants are
    # reviewed pins, never populated from the current filesystem at load time.
    def source_profile(root: File.expand_path('..', __dir__))
      root = File.expand_path(root)
      actual = SOURCE_PINS.to_h do |relative, expected|
        path = File.join(root, relative)
        digest = File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
        [relative, {'expected_sha256'=>expected, 'actual_sha256'=>digest,
          'matches'=>digest == expected}]
      rescue SystemCallError
        [relative, {'expected_sha256'=>expected, 'actual_sha256'=>nil, 'matches'=>false}]
      end
      supported = actual.values.all? { |row| row['matches'] == true }
      deep_freeze({'version'=>VERSION,
        'status'=>supported ? 'AUTHENTICATED_PINNED_SOURCES' : 'SOURCE_PIN_MISMATCH',
        'supported'=>supported, 'source_sha256'=>actual,
        'selection_authorized'=>false, 'retention_authorized'=>false,
        'deletion_authorized'=>false})
    rescue StandardError => error
      deep_freeze({'version'=>VERSION, 'status'=>'SOURCE_PROFILE_FAILED_CLOSED',
        'supported'=>false, 'source_sha256'=>{}, 'reason'=>"source profile refused: #{error.class}",
        'selection_authorized'=>false, 'retention_authorized'=>false,
        'deletion_authorized'=>false})
    end

    def valid_source_profile?(profile)
      return false unless profile.is_a?(Hash) && profile['version'] == VERSION &&
        profile['supported'] == true && profile['status'] == 'AUTHENTICATED_PINNED_SOURCES' &&
        profile['source_sha256'].is_a?(Hash) && profile['source_sha256'].keys.sort == SOURCE_PINS.keys

      profile['source_sha256'].all? do |relative, row|
        row.is_a?(Hash) && row['matches'] == true &&
          row['expected_sha256'] == SOURCE_PINS[relative] &&
          row['actual_sha256'] == SOURCE_PINS[relative]
      end && profile['selection_authorized'] == false &&
        profile['retention_authorized'] == false && profile['deletion_authorized'] == false
    rescue StandardError
      false
    end

    def valid_move?(args, nregs)
      args.is_a?(Array) && args.length == 2 &&
        physical_register?(args[0], nregs) && physical_register?(args[1], nregs)
    end
    private_class_method :valid_move?

    def validate_record_stream(record, require_entry:)
      return 'malformed record identity' unless record.is_a?(Hash) &&
        record['id'].is_a?(Integer) && record['id'] >= 0

      nregs = record['nregs']
      nlocals = record['nlocals']
      ilen = record['ilen']
      instructions = record['instructions']
      unless nregs.is_a?(Integer) && nregs.positive? && nlocals.is_a?(Integer) &&
          nlocals.positive? && nlocals <= nregs && ilen.is_a?(Integer) && ilen.positive? &&
          instructions.is_a?(Array) && !instructions.empty? &&
          instructions.length <= MAX_TOTAL_INSTRUCTIONS
        return 'malformed register layout or instruction stream'
      end

      pcs = []
      previous_encoded_length = nil
      instructions.each_with_index do |row, index|
        unless row.is_a?(Hash) && row['pc'].is_a?(Integer) && row['pc'] >= 0 &&
            row['pc'] < ilen && row['op'].is_a?(String) && row['args'].is_a?(Array) &&
            row['args'].all? { |arg| arg.is_a?(Integer) && arg >= 0 }
          return 'malformed instruction metadata'
        end
        opcode = Chiburu::OPCODES.find { |name, _format| name == row['op'] }
        return "unsupported opcode in instruction stream: #{row['op']}" unless opcode
        operand_format = opcode[1]
        expected_length = operand_format == 'Z' ? 0 : operand_format.length
        return 'malformed instruction operand count' unless row['args'].length == expected_length
        return 'instruction operand is outside its RITE field width' unless
          operands_fit_format?(row['args'], operand_format)
        return 'malformed core marker metadata' if
          (row.key?('core_operation') && !SEND_OPS.include?(row['op'])) ||
          (row.key?('core_fixed') && !SEND_OPS.include?(row['op']))

        encoded_length = Chiburu::OPERAND_LENGTHS.fetch(operand_format)
        if index.zero?
          return 'instruction stream must begin at pc zero' unless row['pc'].zero?
        else
          return 'instruction PCs do not match the RITE encoding' unless
            row['pc'] == pcs.last + previous_encoded_length
        end
        pcs << row['pc']
        previous_encoded_length = encoded_length
      end
      return 'instruction length does not match the RITE encoding' unless
        pcs.last + previous_encoded_length == ilen

      if require_entry
        entries = instructions.each_with_index.select { |row, _idx| row['op'] == 'ENTER' }
        return 'one leading ENTER with no optional-argument branch is required' unless
          entries.length == 1 && entries.first[1].zero? && valid_entry_without_optionals?(entries.first[0])
      end

      children = record['children']
      return 'malformed child IREP list' unless children.is_a?(Array) &&
        children.all? { |id| id.is_a?(Integer) && id >= 0 } && children.uniq.length == children.length

      handlers = record['catch_handlers']
      return 'malformed catch/ensure table' unless valid_catch_handlers?(record, handlers)
      nil
    rescue StandardError
      'malformed record metadata'
    end
    private_class_method :validate_record_stream

    def operands_fit_format?(args, format)
      return args.is_a?(Array) && args.empty? if format == 'Z'
      widths = format.each_char.map do |field|
        case field
        when 'B' then 0xff
        when 'S' then 0xffff
        when 'W' then 0xffffff
        else return false
        end
      end
      args.length == widths.length && args.each_with_index.all? do |value, index|
        value.is_a?(Integer) && value >= 0 && value <= widths[index]
      end
    rescue StandardError
      false
    end
    private_class_method :operands_fit_format?

    def valid_entry_without_optionals?(instruction)
      return false unless instruction.is_a?(Hash) && instruction['op'] == 'ENTER' &&
        !instruction.key?('core_operation') && !instruction.key?('core_fixed')
      args = instruction['args']
      return false unless args.is_a?(Array) && args.length == 1
      aspec = args[0]
      aspec.is_a?(Integer) && aspec.between?(0, 0x00ff_ffff) && ((aspec >> 13) & 31).zero?
    rescue StandardError
      false
    end
    private_class_method :valid_entry_without_optionals?

    def valid_catch_handlers?(record, handlers)
      return false unless handlers.is_a?(Array)
      instructions = record['instructions']
      ilen = record['ilen']
      return false unless instructions.is_a?(Array) && ilen.is_a?(Integer)
      pcs = instructions.map { |row| row.is_a?(Hash) ? row['pc'] : nil }
      return false unless pcs.all? { |pc| pc.is_a?(Integer) && pc >= 0 && pc < ilen } &&
        pcs.uniq.length == pcs.length
      boundaries = (pcs + [ilen]).to_set
      handlers.all? do |handler|
        handler.is_a?(Hash) && handler.keys.to_set == %w[type begin end target].to_set &&
          [0, 1].include?(handler['type']) && handler['begin'].is_a?(Integer) &&
          handler['end'].is_a?(Integer) && handler['target'].is_a?(Integer) &&
          handler['begin'] < handler['end'] && pcs.include?(handler['begin']) &&
          boundaries.include?(handler['end']) && pcs.include?(handler['target'])
      end
    rescue StandardError
      false
    end
    private_class_method :valid_catch_handlers?

    def build_cfg(record)
      instructions = record['instructions']
      by_pc = instructions.each_with_index.to_h { |row, index| [row['pc'], index] }
      edges = Array.new(instructions.length) { [] }
      instructions.each_with_index do |row, index|
        op = row['op']
        args = row['args']
        next_index = index + 1 < instructions.length ? index + 1 : nil
        next_pc = next_index ? instructions[next_index]['pc'] : record['ilen']

        if TERMINAL_OPS.include?(op)
          edges[index] = []
        elsif BRANCH_OPS.include?(op)
          expected_args = %w[JMP JMPUW].include?(op) ? 1 : 2
          return [nil, 'malformed branch operand shape'] unless args.length == expected_args
          if expected_args == 2 && !physical_register?(args[0], record['nregs'])
            return [nil, 'branch condition register is outside physical registers']
          end
          raw = %w[JMP JMPUW].include?(op) ? args[0] : args[1]
          return [nil, 'branch offset is outside the RITE operand range'] unless raw.is_a?(Integer) && raw.between?(0, 0xffff)
          signed = raw >= 32_768 ? raw - 65_536 : raw
          target_pc = next_pc + signed
          target_index = by_pc[target_pc]
          return [nil, 'branch target is not an instruction boundary'] unless target_index || target_pc == record['ilen']
          successors = target_index ? [target_index] : []
          successors << next_index if !%w[JMP JMPUW].include?(op) && next_index
          edges[index] = successors.uniq
        else
          edges[index] = next_index ? [next_index] : []
        end
      end

      handlers = record['catch_handlers']
      handlers.each do |handler|
        target = by_pc[handler['target']]
        return [nil, 'catch/ensure target is not an instruction boundary'] unless target
        instructions.each_with_index do |row, index|
          next unless row['pc'] >= handler['begin'] && row['pc'] < handler['end']
          edges[index] << target unless edges[index].include?(target)
        end
      end
      [{edges: edges, handlers: handlers}, nil]
    rescue StandardError
      [nil, 'malformed CFG metadata']
    end
    private_class_method :build_cfg

    def reachable_from(edges, start, forbidden: nil)
      return Set.new unless start.is_a?(Integer) && start >= 0 && start < edges.length && start != forbidden
      seen = Set[start]
      queue = [start]
      until queue.empty?
        node = queue.shift
        edges[node].each do |child|
          next if child == forbidden || seen.include?(child)
          seen.add(child)
          queue << child
        end
      end
      seen
    end
    private_class_method :reachable_from

    def can_reach(edges, target)
      reverse = Array.new(edges.length) { [] }
      edges.each_with_index do |children, index|
        children.each { |child| reverse[child] << index }
      end
      reachable_from(reverse, target)
    end
    private_class_method :can_reach

    def reachable_without?(edges, start, forbidden, target)
      reachable_from(edges, start, forbidden: forbidden).include?(target)
    end
    private_class_method :reachable_without?

    def descendant_records(record, records)
      children = record['children']
      return [[], nil] if children.empty?
      return [nil, 'child IREPs are present but no complete IREP index was supplied'] unless records.is_a?(Hash)
      root = records[record['id']]
      return [nil, 'root record is not the indexed IREP record'] unless root == record

      seen = Set[record['id']]
      rows = []
      queue = children.map { |id| [id, 1] }
      total_instructions = 0
      until queue.empty?
        id, depth = queue.shift
        return [nil, 'repeated or cyclic child IREP reference'] unless seen.add?(id)
        child = records[id]
        return [nil, 'child IREP is missing from the complete index'] unless child.is_a?(Hash) && child['id'] == id
        reason = validate_record_stream(child, require_entry: true)
        return [nil, "malformed child IREP: #{reason}"] if reason
        total_instructions += child['instructions'].length
        return [nil, 'child IREP census exceeds the bounded instruction budget'] if
          rows.length >= MAX_DESCENDANTS || total_instructions > MAX_TOTAL_INSTRUCTIONS
        rows << [child, depth]
        child['children'].each { |child_id| queue << [child_id, depth + 1] }
      end
      [rows, nil]
    rescue StandardError
      [nil, 'child IREP census failed closed']
    end
    private_class_method :descendant_records

    def capture_census_conflict(root, descendants, aliases)
      root_nlocals = root['nlocals']
      descendants.each do |child, depth|
        child['instructions'].each do |row|
          next unless %w[GETUPVAR SETUPVAR].include?(row['op'])
          args = row['args']
          return 'malformed captured-slot operands' unless args.is_a?(Array) && args.length == 3
          return 'malformed captured-slot register or lexical depth' unless
            physical_register?(args[0], child['nregs']) && args[1].is_a?(Integer) &&
            args[1] >= 0 && args[2].is_a?(Integer) && args[2] >= 0
          next unless args[2] == depth - 1
          return 'captured-slot index is outside the ancestor local frame' unless args[1] < root_nlocals
          return 'a child closure can read or write a candidate Array alias' if aliases.include?(args[1])
        end
      end
      nil
    rescue StandardError
      'capture census failed closed'
    end
    private_class_method :capture_census_conflict

    def callback_kind_capture_conflict(root, descendants, candidate_registers)
      root_nregs = root['nregs']
      parents = {}
      records_by_id = {root['id']=>root}
      descendants.each do |child, _depth|
        records_by_id[child['id']] = child
        child['children'].each { |child_id| parents[child_id] = child['id'] }
      end
      root['children'].each { |child_id| parents[child_id] = root['id'] }

      descendants.each do |child, depth|
        child['instructions'].each do |row|
          next unless %w[GETUPVAR SETUPVAR].include?(row['op'])
          args = row['args']
          return 'malformed captured-slot operands' unless args.is_a?(Array) && args.length == 3
          return 'malformed captured-slot register or lexical depth' unless
            physical_register?(args[0], child['nregs']) &&
            args[1].is_a?(Integer) && args[1] >= 0 &&
            args[2].is_a?(Integer) && args[2] >= 0

          # A child at lexical depth d can address at most its d-th known
          # ancestor. vm_upvar uses unchecked physical-register addressing,
          # so unknown outer frames and out-of-frame B operands fail closed.
          return 'captured-slot target escapes the indexed lexical subtree' if args[2] >= depth

          # vm_upvar/vm_set_upvar address the selected ancestor's physical
          # register array directly. The runtime does not bound B by nlocals,
          # so validate every known in-tree target against that ancestor's
          # nregs, including temporary slots.
          target_id = child['id']
          (args[2] + 1).times { target_id = parents[target_id] }
          return 'captured-slot target escapes the indexed lexical subtree' unless
            target_id && records_by_id.key?(target_id)
          target = records_by_id.fetch(target_id)
          return 'captured-slot index is outside the ancestor physical frame' unless
            args[1] < target['nregs']
          next unless target_id == root['id'] && row['op'] == 'SETUPVAR'
          return 'a child closure can overwrite a candidate Array alias' if
            candidate_registers.include?(args[1])
        end
      end
      nil
    rescue StandardError
      'callback Array-kind capture census failed closed'
    end
    private_class_method :callback_kind_capture_conflict

    def frame_publication_route?(record, instruction, include_closure_ops: false)
      op = instruction['op']
      return true if include_closure_ops && FRAME_PUBLICATION_OPS.include?(op)
      return false unless SEND_OPS.include?(op)
      args = instruction['args']
      expected = %w[SEND0 SSEND0].include?(op) ? 2 : 3
      return true unless args.is_a?(Array) && args.length == expected
      symbols = record['symbols']
      return true unless symbols.is_a?(Array) && args[1].is_a?(Integer) &&
        args[1] >= 0 && args[1] < symbols.length && symbols[args[1]].is_a?(String)
      # A send-family call on a live local alias may publish a Binding through
      # its dynamic selector (for example send(:binding)) before the fresh
      # Array is created. The caller applies this predicate only when a
      # preserved alias occupies a local slot; temporary-register aliases do
      # not need this lexical-frame restriction.
      FactEffects::FRAME_PUBLICATION_SELECTORS.include?(symbols[args[1]])
    rescue StandardError
      true
    end
    private_class_method :frame_publication_route?

    def decode_hash(args, nregs)
      return [false, nil, nil] unless args.is_a?(Array) && args.length == 2
      destination, count = args
      return [false, nil, nil] unless physical_register?(destination, nregs) &&
        count.is_a?(Integer) && count >= 0 && count <= 0xffff
      last = count.zero? ? destination : destination + (count * 2) - 1
      return [false, nil, nil] unless physical_register?(last, nregs)
      [true, destination, count]
    end
    private_class_method :decode_hash

    def valid_array_producer?(instruction, nregs)
      return false unless instruction.is_a?(Hash) && !instruction.key?('core_operation') &&
        !instruction.key?('core_fixed')
      args = instruction['args']
      case instruction['op']
      when 'ARRAY'
        args.is_a?(Array) && args.length == 2 &&
          physical_register?(args[0], nregs) && args[1].is_a?(Integer) && args[1].positive? &&
          args[1] <= 0xffff && physical_register?(args[0] + args[1] - 1, nregs)
      when 'ARRAY2'
        args.is_a?(Array) && args.length == 3 &&
          physical_register?(args[0], nregs) && physical_register?(args[1], nregs) &&
          args[2].is_a?(Integer) && args[2].positive? && args[2] <= 0xffff &&
          physical_register?(args[1] + args[2] - 1, nregs)
      when 'ARYCAT'
        args.is_a?(Array) && args.length == 1 &&
          physical_register?(args[0], nregs) && physical_register?(args[0] + 1, nregs)
      else
        false
      end
    rescue StandardError
      false
    end
    private_class_method :valid_array_producer?

    def unique_instruction_index(instructions, sought)
      pc = sought['pc']
      matches = instructions.each_index.select do |index|
        row = instructions[index]
        row.is_a?(Hash) && row['pc'] == pc && row['op'] == sought['op'] && row['args'] == sought['args']
      end
      matches.length == 1 ? matches.first : nil
    end
    private_class_method :unique_instruction_index

    def token_producer_pc(record, token)
      return unless token.is_a?(Array) && token.length >= 2 && token.length <= 8
      return unless token[0] == record['id'] && token[1].is_a?(Integer) && token[1] >= 0
      token[1]
    end
    private_class_method :token_producer_pc

    def fresh_token(record_id, pc)
      [:fresh_array, record_id, pc].freeze
    end
    private_class_method :fresh_token

    def physical_register?(register, nregs)
      register.is_a?(Integer) && register >= 0 && register < nregs
    end
    private_class_method :physical_register?

    def freeze_result(supported:, preserved_registers:, producer_pc:, reason:)
      {supported: supported == true,
        preserved_registers: preserved_registers.sort.freeze,
        producer_pc: producer_pc,
        reason: reason&.to_s&.freeze}.freeze
    end
    private_class_method :freeze_result

    def deep_freeze(value)
      case value
      when Hash
        value.each { |key, child| deep_freeze(key); deep_freeze(child) }
      when Array
        value.each { |child| deep_freeze(child) }
      when String
        value.freeze
      end
      value.freeze
    end
    private_class_method :deep_freeze
  end
end
