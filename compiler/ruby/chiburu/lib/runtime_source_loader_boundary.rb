# frozen_string_literal: true

require 'digest'
require 'set'

module ChiburuPrototype
  # Source-bound evidence for one narrow fact: the authenticated HostCodec
  # full-direct emission has no execution edge from its Ruby runtime into the
  # captured source-root loader. This is not a root-closure or deletion proof.
  module RuntimeSourceLoaderBoundary
    VERSION = 'runtime-source-loader-boundary-v140'
    LOADER_SELECTORS = %w[require require_relative load autoload].freeze
    LOADER_NAME_RX = /(?:source[_-]?root|source[_-]?loader|autoload(?:[_-]?dispatch)?|require[_-]?relative|(?:^|_)require(?:_|$)|(?:^|_)loader(?:_|$)|(?:^|_)load[_-]?(?:source|root|feature|file|path)(?:_|$))/i
    FORBIDDEN_WAT_CALLS = %w[
      vm_source_loader vm_source_root vm_source_root_dispatch vm_autoload_dispatch
      vm_require vm_require_relative vm_load_source vm_load_root vm_loader_dispatch
    ].freeze
    FORBIDDEN_GETCONST_CALLS = %w[
      $vm_object_constant_get $vm_object_constant_path $vm_send $vm_exec
      $vm_object_exec_method $vm_object_call_closure $vm_object_hook
    ].freeze

    # These pins name the reviewed sources that can construct, transform, or
    # execute the generated direct runtime. Changing any one requires a fresh
    # semantic review before this boundary can certify again.
    SOURCE_SHA256 = {
      'lib/array_completion_runtime.rb' => '1d3b49bc25ff4a312a6455bcce1a910528fbb273dda59b5a838e627347aa1881',
      'lib/array_initialize_conversion.rb' => '64f12fa2ea6fe85898055c52b7e763a28f65a20a9372d1da766083a7b53c954c',
      'lib/core_library_parity.rb' => '0702cce647e46d388da517adc5e4527861525b6b5cca775db0e999539c25b148',
      'lib/core_operations_runtime.rb' => '9658e098bb9ffb8996516711f408e2292d0411b47e9f2420df52e863ed3c48b6',
      'lib/enumerator_continuation.rb' => 'e98c7ed0556a1dc40ee082604bfba81ece44acaa4bf4e7d1361d13199f5ec914',
      'lib/execution_compiler.rb' => '5be32b61bcf55c5a5ad1d44da4d0b8c2c73deefefa9bd7901743f5f317e34ed6',
      'lib/generic_generator.rb' => '85aa1a880531ac785ce955ecaac4cb4eb7a9675fcdb737bf28182b0ca4fd0b60',
      'lib/lexical_super_runtime.rb' => '1a704f98469de8cf81679316bef73acd66be79668d809b02baa78d2e6784aad1',
      '../capture/snapshot_identity.rb' => 'f24bb5f6746062a2e0266fbf7e97379be67504df12a9ecf9ed573dc58848816f',
      '../capture/native_rite_runtime.rb' => '0eb5ba88fb28e3f318fcb087d412171ba45fe5ca3a0dd4112048a1e2219adeeb',
      'lib/host_codec_entry_contract.rb' => '7d4fea38c23cc33d86c5156a7ec54106a87003e9df4427b4d08332b87568d47c',
      'lib/missing_method_aot.rb' => 'c4dcfb68a04a39e28a4c5afa71830ef5001a93e03381885e847edd634776db58',
      'lib/native_callback_continuation.rb' => '60208bf385d11c1c0fb789d5a2dffe280862460506bee8582b6ae23d6e11d774',
      'lib/native_runtime_edge_audit.rb' => '37b515f6c5d74802bf21ae70f1b0b5bd025fda33b0f72237046210903ebce0f3',
      'lib/native_value_runtime.rb' => '2cadafdcb3dc5f2d3f9e5fbebda1d456e7d6f42d7df6393fb35f6a8dc64684c3',
      'lib/project_capture.rb' => '49d8a2464ec5b6f3ba758e30872d523536b88c06b4c0ed291359dccee406f438',
      'lib/reflection_format_runtime.rb' => '56c2da85f03bed97399d5bea125c5881fd949ad0e47723771a4905d3a7c03ee5',
      'lib/string_runtime.rb' => 'ea975364fc2794e7f9eeae34f534b4547ef205b9bd4869b4bbdcba3f5f2def0c',
      'lib/vm_collection_parity.rb' => '76e7b42e07c919a7c03e8a9960b169f69516082516c1c75acd3dc6a3c5b950ef',
      'lib/vm_execution_ext.rb' => 'dd58a47379d31621e7a644bd92c15d018c9d88cbd3d40f9480c4b631eb7c33f5',
      'lib/vm_object_parity.rb' => 'ad2dad1466c84f49860fd743c47908707286e90c3ad430dfd2ffcd90c0422333',
      'lib/vm_regexp_parity.rb' => '435992858016e94f5502f35bb1db5455df876018f5b4d92cd74701718a570105',
      'lib/vm_resources.rb' => 'e6d0d79633ea86b5e0a44dab1ab0ebe60dbc7336497d6e51c4eedbd17a439f9d',
      'lib/vm_scalar_parity.rb' => 'a274e6d5cda670510247439adc175a8e370e5fb1c808e4b405ed7ef689573db5',
      'lib/vm_time_parity.rb' => 'a82167861e7691a4df726fad827af5d04f28c257046d320c40508fe751dfe81b',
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
      'lib/vm_object_parity.wat' => '4394c0b32b5387f5779c61d51305e7f657e4fc5112df12a3c0ede960dcffec01',
      'host.mjs' => 'e46838089a1ab9f4a41d56e3963afbf8a660c41cbffb7efa317d0330fd1300ce'
    }.freeze
    WAT_RESOURCE_TREE_SHA256 = '94e1aa2802eea164de5b4e7fac0c78bdbb48edbc562b183f5de1478dbadadeb2'

    EXPECTED_METHOD_CHAINS = {
      'generate' => %w[VmResources VmTimeParity ArrayCompletionRuntime GenericGenerator WatGenerator],
      'runtime_template' => %w[VmRegexpParity VmObjectParity VmScalarParity VMCollectionParity
        VmExecutionExt EnumeratorContinuation StringRuntime
        NativeValueRuntime ArrayCompletionRuntime GenericGenerator],
      'builtins' => %w[VmRegexpParity VmTimeParity VmObjectParity VmScalarParity VMCollectionParity
        VmExecutionExt ArrayInitializeConversion NativeCallbackContinuation StringRuntime
        NativeValueRuntime ArrayCompletionRuntime GenericGenerator],
      'handler' => %w[VmRegexpParity VmObjectParity VmScalarParity VMCollectionParity VmExecutionExt
        EnumeratorContinuation NativeValueRuntime ArrayCompletionRuntime GenericGenerator]
    }.freeze

    SOURCE_LOADER_KEYS = %w[
      autoload_import autoloads bundle_digest core_apis entry_root environment_sites events
      host_initialization initialization_only_api_sites native_extensions plan query_sites
      record_paths source_roots states version
    ].to_set.freeze
    RUNTIME_IMPORTS = [
      ['tiny_host', 'call'], ['tiny_host', 'time_now'],
      ['tiny_host', 'time_local_epoch'], ['tiny_host', 'time_local_offset'],
      ['tiny_host', 'time_local_dst']
    ].map(&:freeze).freeze

    module_function

    # Every call recomputes the proof from the exact in-process generator and
    # authenticated audit. Serialized reports are never evidence inputs.
    def prove(generator:, runtime_edge_audit:)
      report = base_report
      failures = []
      failures << 'exact GenericGenerator class required' unless
        defined?(ChiburuPrototype::GenericGenerator) && generator.instance_of?(GenericGenerator)
      failures << 'full-direct all_saved compiler context required' unless full_direct_all_saved?(generator)
      failures << 'exact audited HostCodec Result required' unless
        defined?(ChiburuPrototype::NativeRuntimeEdgeAudit::Result) &&
        runtime_edge_audit.instance_of?(NativeRuntimeEdgeAudit::Result)
      return refusal(report, failures) unless failures.empty?

      snapshot = generator.instance_variable_get(:@snapshot)
      wat = runtime_edge_audit.emitted_wat
      unless runtime_edge_audit.entry_contract == 'host_call_json_env' &&
          runtime_edge_audit.validate_for_compiler_context(generator: generator,
            snapshot: snapshot, emitted_wat: wat)
        failures << 'audit does not bind the exact current generator/snapshot/WAT under HostCodec'
      end
      unless runtime_edge_audit.coverage_complete? && audit_coverage_complete?(runtime_edge_audit)
        failures << 'native syntax/indirect-call coverage is incomplete'
      end
      manifest = runtime_edge_audit.entry_manifest
      unless host_entry_manifest_valid?(manifest, wat)
        failures << 'HostCodec entry manifest is absent or does not keep the raw app body private'
      end

      source_root = compiler_source_root(generator)
      source_result = check_source_pins(source_root)
      report['source_binding'] = source_result
      failures.concat(source_result.fetch('failures'))
      method_result = check_loaded_method_chains(generator, source_root)
      report['loaded_emitter_methods'] = method_result
      failures.concat(method_result.fetch('failures'))

      source_metadata = check_source_metadata(snapshot)
      report['snapshot_loader_metadata'] = source_metadata
      failures.concat(source_metadata.fetch('failures'))
      map_result = check_loader_mappings(snapshot)
      report['loader_named_mappings'] = map_result
      failures.concat(map_result.fetch('failures'))

      wat_result = scan_emitted_wat(wat, runtime_edge_audit.emitted_symbol_ids)
      report['emitted_wat_contract'] = wat_result
      failures.concat(wat_result.fetch('failures'))

      if failures.empty?
        deep_freeze(report.merge('certified_source_loader_boundary'=>true,
          'status'=>'CERTIFIED_NO_RUNTIME_SOURCE_ROOT_LOADER_EDGE',
          'property'=>'the exact audited HostCodec full-direct emission has no runtime source-root loader execution edge',
          'compiler_source_bundle_sha256'=>runtime_edge_audit.compiler_sources_sha256,
          'emitted_wat_sha256'=>runtime_edge_audit.wat_sha256,
          'snapshot_sha256'=>runtime_edge_audit.snapshot_sha256,
          'pending_autoload_target_ireps'=>source_metadata.fetch('pending_target_ireps'),
          'pending_autoload_target_count'=>source_metadata.fetch('pending_target_ireps').length,
          'all_direct_root_closure'=>'EXTERNAL_PREREQUISITE_NOT_PROVED_HERE',
          'required_external_root_categories'=>external_root_categories,
          'consumer_rule'=>'Only a fresh source-bound certificate plus an independently recomputed complete direct-root closure may drop artificial pending-loader roots; otherwise retain all pending roots and load barriers.',
          'selection_authorized'=>false,'retention_authorized'=>false,'deletion_authorized'=>false))
      else
        refusal(report, failures)
      end
    rescue StandardError => error
      refusal(base_report, ["proof refused: #{error.class}: #{error.message}"])
    end

    # Structured WAT inspection is public for diagnostic tests only; it cannot
    # mint the source-bound certificate returned by #prove.
    def scan_emitted_wat(wat, symbol_ids)
      failures = []
      out = {'checks'=>{}, 'failures'=>[]}
      unless wat.is_a?(String) && symbol_ids.is_a?(Hash)
        return {'checks'=>{}, 'failures'=>['WAT and symbol table must be in-process values']}
      end
      module_info = module_children(wat)
      failures.concat(module_info.fetch('failures'))
      return {'checks'=>{}, 'failures'=>failures} unless failures.empty?

      children = module_info.fetch('children')
      import_forms = children.select { |row| row['head'] == 'import' }
      imports = import_forms.map { |row| import_descriptor(row.fetch('ast')) }
      out['checks']['imports'] = imports
      unless imports.include?(RUNTIME_IMPORTS.first) && imports.uniq == imports &&
          imports.all? { |entry| RUNTIME_IMPORTS.include?(entry) }
        failures << 'module imports differ from the reviewed tiny_host runtime host APIs'
      end
      if children.any? { |row| row['head'] == 'start' }
        failures << 'module start function bypasses the app_call boundary'
      end
      unexpected_executor_names = children.filter_map do |row|
        name = row['name']
        name if name && name.match?(LOADER_NAME_RX)
      end
      failures << 'emitted module declares a source-loader/autoload execution function' unless unexpected_executor_names.empty?
      out['checks']['source_loader_named_functions'] = unexpected_executor_names

      function_rows = children.select { |row| row['head'] == 'func' }
      functions = function_rows.group_by { |row| row['name']&.delete_prefix('$') }.reject { |name, _| name.nil? }
      %w[vm_send vm_constant vm_object_lexical_constant_checked vm_object_constant_get hce_raw_app_call].each do |name|
        if functions[name]&.length != 1
          failures << "expected exactly one emitted function $#{name}"
        end
      end
      out['checks']['required_runtime_functions'] = %w[vm_send vm_constant
        vm_object_lexical_constant_checked vm_object_constant_get hce_raw_app_call]
      return {'checks'=>out.fetch('checks'), 'failures'=>failures} unless failures.empty?

      by_name = functions.transform_values { |rows| rows.first.fetch('ast') }
      vm_send = by_name.fetch('vm_send')
      vm_constant = by_name.fetch('vm_constant')
      lexical = by_name.fetch('vm_object_lexical_constant_checked')
      const_get = by_name.fetch('vm_object_constant_get')
      raw_app = by_name.fetch('hce_raw_app_call')
      calls = {
        'vm_send'=>call_targets(vm_send),
        'vm_constant'=>call_targets(vm_constant),
        'vm_object_lexical_constant_checked'=>call_targets(lexical),
        'vm_object_constant_get'=>call_targets(const_get)
      }
      out['checks']['runtime_call_targets'] = calls

      unless calls['vm_send'].include?('$vm_lookup') && calls['vm_send'].include?('$vm_object_exec_method')
        failures << '$vm_send does not follow the reviewed static lookup/mapped-method path'
      end
      loader_builtin_ids = LOADER_SELECTORS.filter_map { |name| symbol_ids[name] }.uniq
      loader_builtin_arms = loader_builtin_ids.select { |id| selector_name_arm?(vm_send, id) }
      out['checks']['loader_builtin_symbol_ids'] = loader_builtin_ids
      out['checks']['loader_builtin_arms'] = loader_builtin_arms
      failures << '$vm_send has a native require/load/autoload builtin arm' unless loader_builtin_arms.empty?
      unknown_vm_send_calls = calls['vm_send'].select { |target| forbidden_wat_call?(target) }
      failures << '$vm_send directly calls a source-loader executor' unless unknown_vm_send_calls.empty?

      unless calls['vm_constant'].include?('$vm_object_constant') &&
          (calls['vm_constant'] & FORBIDDEN_GETCONST_CALLS).empty?
        failures << '$vm_constant is not the reviewed static constant lookup'
      end
      lexical_dispatch = calls['vm_object_lexical_constant_checked'] & FORBIDDEN_GETCONST_CALLS
      unless calls['vm_object_lexical_constant_checked'].include?('$vm_object_constant') && lexical_dispatch.empty?
        failures << 'GETCONST lexical-constant misses can enter const_missing or another execution path'
      end
      unless calls['vm_object_constant_get'].include?('$vm_lookup') &&
          calls['vm_object_constant_get'].include?('$vm_object_exec_method')
        failures << 'explicit const_get no longer follows the reviewed mapped const_missing path'
      end
      out['checks']['explicit_const_get_mapped_const_missing'] = true
      out['checks']['getconst_constant_missing_dispatch'] = false

      raw_exports = direct_export_names(raw_app)
      raw_top_level_exports = children.filter_map do |row|
        next unless row['head'] == 'export'
        target = exported_function_target(row.fetch('ast'))
        target if target == '$hce_raw_app_call'
      end
      raw_exports.concat(raw_top_level_exports)
      out['checks']['raw_app_exports'] = raw_exports
      failures << 'private raw app body is exported' unless raw_exports.empty?
      app_wrappers = function_rows.select do |row|
        row['ast'] && direct_export_names(row['ast']).include?('app_call')
      end
      unless app_wrappers.length == 1 && call_targets(app_wrappers.first.fetch('ast')).include?('$hce_raw_app_call')
        failures << 'HostCodec app_call gate is missing, duplicated, or bypasses its private raw body'
      end
      out['checks']['host_app_call_export_count'] = app_wrappers.length
      out['checks']['reviewed_host_gate_present'] = true if failures.empty?
      {'checks'=>out.fetch('checks'), 'failures'=>failures}
    rescue StandardError => error
      {'checks'=>out.fetch('checks', {}), 'failures'=>["structured WAT scan refused: #{error.class}: #{error.message}"]}
    end

    def full_direct_all_saved?(generator)
      return false unless generator.instance_of?(GenericGenerator)
      generator.instance_variable_get(:@full_direct) == true &&
        generator.instance_variable_get(:@retention_mode) == 'all_saved' &&
        generator.instance_variable_get(:@full_retention) == 'all_saved'
    rescue StandardError
      false
    end

    def audit_coverage_complete?(audit)
      report = audit.report
      coverage = report.fetch('coverage')
      return false unless coverage.fetch('native_runtime_edge_coverage_complete') == true
      return false unless coverage.fetch('unsupported_call_syntax_count').zero?
      return false unless coverage.fetch('unclassified_native_callsite_count').zero?
      return false unless coverage.fetch('unclassified_indirect_callsite_count').zero?
      Array(report.fetch('native_indirect_edges')).none? do |row|
        row['classification'] == 'unclassified_all_irep_retention'
      end
    rescue StandardError
      false
    end

    def host_entry_manifest_valid?(manifest, wat)
      return false unless manifest.is_a?(Hash)
      return false unless manifest['entry_export'] == 'app_call' &&
        manifest['raw_body_private'] == true && manifest['deletion_authority'] == false &&
        manifest['profile'] == HostCodecEntryContract::PROFILE_SPEC
      return false unless manifest['output_wat_sha256'] == Digest::SHA256.hexdigest(wat.b)
      true
    rescue StandardError
      false
    end

    def compiler_source_root(generator)
      source = generator.method(:generate).source_location&.first
      raise ArgumentError, 'generator has no loaded generate source location' unless source
      lib = File.dirname(File.realpath(source))
      raise ArgumentError, 'generator source is outside the reviewed lib root' unless File.basename(lib) == 'lib'
      File.dirname(lib)
    end

    def check_source_pins(root)
      failures = []
      observed = {}
      SOURCE_SHA256.each do |relative, expected|
        path = File.join(root, relative)
        unless File.file?(path)
          failures << "reviewed source missing: #{relative}"
          next
        end
        actual = Digest::SHA256.file(path).hexdigest
        observed[relative] = actual
        failures << "reviewed source changed: #{relative}" unless actual == expected
      end
      tree_digest = wat_resource_tree_digest(root)
      failures << 'runtime WAT resource inventory or bytes changed' unless tree_digest == WAT_RESOURCE_TREE_SHA256
      {'complete'=>failures.empty?, 'source_sha256'=>observed,
        'wat_resource_tree_sha256'=>tree_digest, 'failures'=>failures}
    rescue StandardError => error
      {'complete'=>false,'source_sha256'=>{},'failures'=>["source pin check refused: #{error.class}: #{error.message}"]}
    end

    def wat_resource_tree_digest(root)
      files = Dir.glob(File.join(root, 'lib', '**', '*.wat')).sort
      digest = Digest::SHA256.new
      files.each do |path|
        relative = path.delete_prefix(root + File::SEPARATOR)
        bytes = File.binread(path)
        digest.update([relative.bytesize].pack('N'))
        digest.update(relative.b)
        digest.update([bytes.bytesize].pack('Q>'))
        digest.update(bytes)
      end
      digest.hexdigest
    end

    def check_loaded_method_chains(generator, root)
      failures = []
      chains = {}
      EXPECTED_METHOD_CHAINS.each do |method_name, expected_owners|
        method = generator.method(method_name)
        entries = []
        while method
          owner = method.owner.name.to_s.split('::').last
          location = method.source_location
          relative = location && location[0].start_with?(root + File::SEPARATOR) ?
            location[0].delete_prefix(root + File::SEPARATOR) : nil
          entries << {'owner'=>owner, 'source'=>relative, 'line'=>location&.last}
          method = method.super_method
        end
        chains[method_name] = entries
        failures << "loaded #{method_name} owner chain differs from reviewed generator" unless
          entries.map { |row| row['owner'] } == expected_owners
        expected_sources = expected_owners.map do |owner|
          SOURCE_SHA256.keys.find do |path|
            File.basename(path, '.rb') == owner_to_source_stem(owner)
          end
        end
        failures << "loaded #{method_name} method source is not in reviewed emitter files" unless
          entries.map { |row| row['source'] } == expected_sources
      end
      {'complete'=>failures.empty?, 'method_chains'=>chains, 'failures'=>failures}
    rescue StandardError => error
      {'complete'=>false,'method_chains'=>{},'failures'=>["loaded method check refused: #{error.class}: #{error.message}"]}
    end

    def owner_to_source_stem(owner)
      {
        'WatGenerator'=>'missing_method_aot', 'GenericGenerator'=>'generic_generator',
        'VmResources'=>'vm_resources', 'VmTimeParity'=>'vm_time_parity',
        'ArrayCompletionRuntime'=>'array_completion_runtime', 'VmRegexpParity'=>'vm_regexp_parity',
        'VmObjectParity'=>'vm_object_parity', 'VmScalarParity'=>'vm_scalar_parity',
        'VMCollectionParity'=>'vm_collection_parity', 'VmExecutionExt'=>'vm_execution_ext',
        'NativeCallbackContinuation'=>'native_callback_continuation',
        'EnumeratorContinuation'=>'enumerator_continuation', 'StringRuntime'=>'string_runtime',
        'NativeValueRuntime'=>'native_value_runtime',
        'ArrayInitializeConversion'=>'array_initialize_conversion'
      }.fetch(owner)
    end

    def check_source_metadata(snapshot)
      source = snapshot['source_loader']
      return {'complete'=>true,'pending_target_ireps'=>[],'source_root_count'=>0,'failures'=>[]} if source.nil?
      return {'complete'=>false,'pending_target_ireps'=>[],'source_root_count'=>0,
        'failures'=>['source_loader metadata is not a Hash']} unless source.is_a?(Hash)
      failures = []
      unknown = source.keys.map(&:to_s) - SOURCE_LOADER_KEYS.to_a
      failures << 'source_loader metadata added an unreviewed executable/state field' unless unknown.empty?
      failures << 'source_loader native extensions are no longer explicitly unsupported' unless
        source['native_extensions'] == 'explicitly unsupported when executed'
      failures << 'source roots/autoloads are not canonical metadata containers' unless
        source.fetch('source_roots', {}).is_a?(Hash) && Array === source.fetch('autoloads', [])
      import = source['autoload_import']
      if import && (!import.is_a?(Hash) || import['version'] != 'autoload-inert-import-v1')
        failures << 'autoload import metadata is no longer the reviewed inert import format'
      end
      roots = source.fetch('source_roots', {})
      unless roots.all? { |path, id| path.is_a?(String) && id.is_a?(Integer) && id >= 0 }
        failures << 'source-root path/IREP inventory is not canonical'
      end
      autoloads = Array(source['autoloads'])
      autoloads.each do |descriptor|
        unless descriptor.is_a?(Hash) && descriptor['owner'].is_a?(String) &&
            descriptor['name'].is_a?(String) && descriptor['feature'].is_a?(String)
          failures << 'autoload descriptor is malformed'
          next
        end
        path = descriptor['path']
        if path.nil?
          failures << 'unresolved autoload metadata is malformed' unless descriptor['resolution'] == 'unresolved'
        elsif !path.is_a?(String) || !roots.key?(path)
          failures << 'autoload target path is absent from the source-root inventory'
        end
      end
      ids = Array(source['autoloads']).filter_map do |descriptor|
        path = descriptor['path'] if descriptor.is_a?(Hash)
        id = roots[path] if path
        id = id.to_i if id.respond_to?(:to_i) && id.to_s.match?(/\A\d+\z/)
        id if id.is_a?(Integer) && id >= 0
      end.uniq.sort
      {'complete'=>failures.empty?, 'pending_target_ireps'=>ids,
        'source_root_count'=>roots.length, 'autoload_descriptor_count'=>Array(source['autoloads']).length,
        'failures'=>failures}
    rescue StandardError => error
      {'complete'=>false,'pending_target_ireps'=>[],'source_root_count'=>0,
        'failures'=>["source_loader metadata check refused: #{error.class}: #{error.message}"]}
    end

    def check_loader_mappings(snapshot)
      failures = []
      offenders = []
      %w[methods core_methods].each do |table|
        snapshot.fetch(table, {}).each_key do |key|
          _owner, selector = key.to_s.split('#', 2)
          offenders << "#{table}:#{key}" if loader_api_selector?(selector)
        end
      end
      snapshot.fetch('method_native_aliases', {}).each do |selector, row|
        mapped_targets = if row.is_a?(Hash)
          %w[name selector original_name native_target].filter_map { |key| row[key] }
        elsif row.is_a?(String)
          [row]
        else
          []
        end
        if loader_api_selector?(selector) || mapped_targets.any? { |value| loader_mapping_target?(value) }
          offenders << "method_native_aliases:#{selector}"
        end
      end
      snapshot.fetch('objects', []).each do |object|
        descriptor = object['method_value'] if object.is_a?(Hash)
        next unless descriptor.is_a?(Hash)
        names = %w[name selector native_target original_name].filter_map { |key| descriptor[key] }
        target = names.join('#')
        offenders << "saved_method_value:#{target}" if names.any? { |value| loader_mapping_target?(value) }
      end
      failures << 'snapshot contains an exact loader API mapping or source-loader executor target' unless offenders.empty?
      {'complete'=>failures.empty?, 'offenders'=>offenders.sort, 'failures'=>failures}
    rescue StandardError => error
      {'complete'=>false,'offenders'=>[],'failures'=>["loader mapping check refused: #{error.class}: #{error.message}"]}
    end

    def loader_api_selector?(value)
      LOADER_SELECTORS.include?(value.to_s.split('#', 2).last)
    end

    def loader_mapping_target?(value)
      loader_api_selector?(value) || forbidden_wat_executor_name?(value)
    end

    def forbidden_wat_executor_name?(value)
      FORBIDDEN_WAT_CALLS.include?(value.to_s.delete_prefix('$'))
    end

    def module_children(wat)
      failures = []
      start = skip_ignorable(wat, 0)
      return {'children'=>[],'failures'=>['emitted WAT is not a module']} unless wat.byteslice(start, 7) == '(module'
      cursor = start + 7
      children = []
      loop do
        cursor = skip_ignorable(wat, cursor)
        if wat.getbyte(cursor) == 41
          cursor += 1
          break
        end
        return {'children'=>[],'failures'=>['malformed top-level WAT module']} unless wat.getbyte(cursor) == 40
        finish = form_finish(wat, cursor)
        form = wat.byteslice(cursor, finish - cursor)
        head, name = form_head_and_name(form)
        parse = %w[import export start].include?(head) || head == 'func' &&
          (name.nil? || name.match?(LOADER_NAME_RX) || name == '$vm_send' || name == '$vm_constant' ||
           name == '$vm_object_lexical_constant_checked' || name == '$vm_object_constant_get' ||
           name == '$hce_raw_app_call' || form.include?('"app_call"'))
        ast = parse ? parse_form(form) : nil
        children << {'head'=>head,'name'=>name,'text'=>form,'ast'=>ast}
        cursor = finish
      end
      return {'children'=>[],'failures'=>['unexpected trailing bytes after WAT module']} unless skip_ignorable(wat, cursor) == wat.bytesize
      {'children'=>children,'failures'=>failures}
    rescue StandardError => error
      {'children'=>[],'failures'=>["WAT structure scan refused: #{error.class}: #{error.message}"]}
    end

    def form_head_and_name(form)
      i = skip_ignorable(form, 0)
      raise ArgumentError, 'form lacks opening parenthesis' unless form.getbyte(i) == 40
      head, i = read_atom(form, i + 1)
      i = skip_ignorable(form, i)
      name = if form.getbyte(i) == 36
        atom, = read_atom(form, i)
        atom
      end
      [head, name]
    end

    def parse_form(form)
      tokens = []
      i = 0
      while i < form.bytesize
        i = skip_ignorable(form, i)
        break if i >= form.bytesize
        byte = form.getbyte(i)
        if byte == 40 || byte == 41
          tokens << byte.chr
          i += 1
        elsif byte == 34
          finish = string_finish(form, i)
          tokens << form.byteslice(i, finish - i)
          i = finish
        else
          atom, i = read_atom(form, i)
          tokens << atom
        end
      end
      stack = [[]]
      tokens.each do |token|
        if token == '('
          child = []
          stack[-1] << child
          stack << child
        elsif token == ')'
          raise ArgumentError, 'unbalanced WAT form' if stack.length == 1
          stack.pop
        else
          stack[-1] << token
        end
      end
      raise ArgumentError, 'unbalanced WAT form' unless stack.length == 1 && stack[0].length == 1
      stack[0][0]
    end

    def read_atom(source, start)
      i = start
      i += 1 while i < source.bytesize && ![9, 10, 13, 32, 40, 41].include?(source.getbyte(i))
      raise ArgumentError, 'expected WAT atom' if i == start
      [source.byteslice(start, i - start), i]
    end

    def skip_ignorable(source, start)
      i = start
      loop do
        i += 1 while i < source.bytesize && [9, 10, 13, 32].include?(source.getbyte(i))
        if source.getbyte(i) == 59 && source.getbyte(i + 1) == 59
          newline = source.index("\n".b, i + 2)
          i = newline ? newline + 1 : source.bytesize
        elsif source.getbyte(i) == 40 && source.getbyte(i + 1) == 59
          i = block_comment_finish(source, i)
        else
          return i
        end
      end
    end

    def block_comment_finish(source, start)
      depth = 1
      i = start + 2
      while i < source.bytesize && depth.positive?
        if source.getbyte(i) == 40 && source.getbyte(i + 1) == 59
          depth += 1
          i += 2
        elsif source.getbyte(i) == 59 && source.getbyte(i + 1) == 41
          depth -= 1
          i += 2
        else
          i += 1
        end
      end
      raise ArgumentError, 'unterminated WAT block comment' unless depth.zero?
      i
    end

    def string_finish(source, start)
      i = start + 1
      escaped = false
      while i < source.bytesize
        byte = source.getbyte(i)
        if escaped
          escaped = false
        elsif byte == 92
          escaped = true
        elsif byte == 34
          return i + 1
        end
        i += 1
      end
      raise ArgumentError, 'unterminated WAT string'
    end

    def form_finish(source, start)
      depth = 0
      i = start
      in_string = false
      escaped = false
      while i < source.bytesize
        byte = source.getbyte(i)
        if in_string
          if escaped
            escaped = false
          elsif byte == 92
            escaped = true
          elsif byte == 34
            in_string = false
          end
          i += 1
        elsif byte == 34
          in_string = true
          i += 1
        elsif byte == 59 && source.getbyte(i + 1) == 59
          newline = source.index("\n".b, i + 2)
          i = newline ? newline + 1 : source.bytesize
        elsif byte == 40 && source.getbyte(i + 1) == 59
          i = block_comment_finish(source, i)
        elsif byte == 40
          depth += 1
          i += 1
        elsif byte == 41
          depth -= 1
          i += 1
          return i if depth.zero?
        else
          i += 1
        end
      end
      raise ArgumentError, 'unterminated WAT form'
    end

    def import_descriptor(ast)
      return [] unless ast.is_a?(Array) && ast[0] == 'import'
      strings = ast.select { |item| item.is_a?(String) && item.start_with?('"') }
      strings.first(2).map { |value| value[1...-1] }
    end

    def call_targets(ast)
      return [] unless ast.is_a?(Array)
      own = if %w[call return_call].include?(ast[0]) && ast[1].is_a?(String) && ast[1].start_with?('$')
        [ast[1]]
      else
        []
      end
      own + ast.flat_map { |child| child.is_a?(Array) ? call_targets(child) : [] }
    end

    def selector_name_arm?(ast, symbol_id)
      return false unless ast.is_a?(Array)
      if ast[0] == 'i32.eq' && ast.length == 3
        left, right = ast[1], ast[2]
        return true if local_name?(left, '$name') && const_i32?(right, symbol_id)
        return true if local_name?(right, '$name') && const_i32?(left, symbol_id)
      end
      ast.any? { |child| child.is_a?(Array) && selector_name_arm?(child, symbol_id) }
    end

    def local_name?(ast, name)
      ast.is_a?(Array) && ast[0] == 'local.get' && ast[1] == name
    end

    def const_i32?(ast, value)
      ast.is_a?(Array) && ast[0] == 'i32.const' && ast[1].to_i == value.to_i
    end

    def direct_export_names(ast)
      return [] unless ast.is_a?(Array)
      ast.select { |row| row.is_a?(Array) && row[0] == 'export' }
        .filter_map { |row| row[1][1...-1] if row[1].is_a?(String) && row[1].start_with?('"') }
    end

    def exported_function_target(ast)
      return unless ast.is_a?(Array) && ast[0] == 'export'
      descriptor = ast[2]
      descriptor[1] if descriptor.is_a?(Array) && descriptor[0] == 'func' && descriptor[1].is_a?(String)
    end

    def forbidden_wat_call?(target)
      bare = target.to_s.delete_prefix('$')
      FORBIDDEN_WAT_CALLS.include?(bare) || bare.match?(LOADER_NAME_RX)
    end

    def external_root_categories
      [
        'all app/core method mapping bodies (mapping metadata remains complete)',
        'saved Closure and Method/UnboundMethod bodies',
        'native callback, symbol-proc, Method#call, Enumerator, and alias producer targets',
        'fixed helpers, native enumerator helpers, and core-fixed instruction targets',
        'all nested RITE child IREPs of retained records',
        'all authenticated native direct-IREP reentry targets and HostCodec root obligations'
      ]
    end

    def base_report
      {'version'=>VERSION,'status'=>'REFUSED','certified_source_loader_boundary'=>false,
        'property'=>nil,'selection_authorized'=>false,'retention_authorized'=>false,
        'deletion_authorized'=>false,'all_direct_root_closure'=>'NOT_CHECKED_BY_THIS_PROOF',
        'failures'=>[]}
    end

    def refusal(report, failures)
      deep_freeze(report.merge('status'=>'REFUSED','certified_source_loader_boundary'=>false,
        'selection_authorized'=>false,'retention_authorized'=>false,'deletion_authorized'=>false,
        'all_direct_root_closure'=>'NOT_CHECKED_BY_THIS_PROOF','failures'=>failures.uniq))
    end

    def deep_freeze(value)
      case value
      when Hash
        value.each { |key, child| deep_freeze(key); deep_freeze(child) }
      when Array
        value.each { |child| deep_freeze(child) }
      end
      value.freeze
    end
  end
end
