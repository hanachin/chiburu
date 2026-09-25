[English](vm-configuration.md)

# VM設定

Chiburuは小さな初期領域から開始し、必要な分だけメモリを拡張します。
Wasm全体の上限と個別の件数上限はビルド時に決めます。[メモリ設計](memory.ja.md)も参照してください。

## 標準値

| 環境変数 | 標準値 | 最大値 | 用途 |
|---|---:|---:|---|
| `CHIBURU_ARENA_BYTES` | 8192 | 65536 | StringとHost replyの各初期領域 |
| `CHIBURU_MEMORY_MAX_BYTES` | 33554432 | 4294901760 | Wasm線形メモリ全体。0はlinker上限なし |
| `CHIBURU_MEMORY_GROW` | 1 | 1 | 0で初期領域からの拡張を無効化 |
| `CHIBURU_MAX_PROGRAM` | RITEから自動 | 16777216 | application RITE領域 |
| `CHIBURU_MAX_STRINGS` | 4194304 | 268435455 | String object |
| `CHIBURU_MAX_FLOATS` | 32 | 1000 | Float |
| `CHIBURU_MAX_ARRAYS` | 1024 | 1024 | Array |
| `CHIBURU_ARRAY_ELEMS` | 4194304 | 268435455 | Array要素 |
| `CHIBURU_MAX_HASHES` | 1024 | 1024 | Hash |
| `CHIBURU_HASH_ELEMS` | 4194304 | 268435455 | Hash要素領域 |
| `CHIBURU_MAX_OBJECTS` | 32 | 63 | user object |
| `CHIBURU_MAX_IVARS` | 128 | 1024 | instance variable |
| `CHIBURU_MAX_CLASSES` | 16 | 16383 | class/module |
| `CHIBURU_MAX_FRAMES` | 16 | 128 | call frame |
| `CHIBURU_MAX_REGS` | 32 | 255 | frameごとのregister |
| `CHIBURU_MAX_ENVS` | 16 | 4096 | closure environment |
| `CHIBURU_MAX_ENUM_CONTEXTS` | 8 | 32 | Enumerator context |
| `CHIBURU_MAX_TIMES` | 256 | 65536 | Time object |
| `CHIBURU_STACK_BYTES` | 131072 | 16777216 | Wasm stack |

文字列・Array/Hashの要素領域・object表は初期容量から拡張します。上限値の全量を最初に確保するわけではありません。要素領域の初期容量は各256スロット、Array/Hash表は各32件、String表は512件です。Hashはkeyとvalueで2スロット使います。その他の補助表やstackは固定容量を持ちます。

`CHIBURU_MEMORY_MAX_BYTES`は65536の倍数で指定し、stack・静的領域・RITE・拡張領域を合計した上限です。`CHIBURU_MEMORY_GROW=0`では各初期領域を超える確保を拒否します。

`CHIBURU_MAX_PROGRAM`、`CHIBURU_MAX_IREPS`、`CHIBURU_MAX_REGS`は通常、RITEから必要量を自動算出します。`CHIBURU_MAX_CLASSES`もCLASS/MODULE/SCLASS命令と選択済み内部クラスから静的な必要量を見積もります。動的な`Class.new`などはRITEだけでは確定できないため、必要なら明示設定します。IREP ID幅は件数に応じてu8/u16/u32から最小のものをビルド時に選びます。u32でclosureを使う構成は、Proc表現の拡張が必要なため現時点では未対応です。

## 変更例

```sh
CHIBURU_MAX_ARRAYS=64 \
CHIBURU_ARRAY_ELEMS=512 \
CHIBURU_ARENA_BYTES=16384 \
rake build
```

設定値はWasmのビルド入力です。変更後は`rake build`でVMを再生成します。

## テスト用profile

互換性テストは大きな入力を扱うため、専用profileを使います。

```sh
CHIBURU_VM_PROFILE=mruby-test rake test
```

アプリのVMには`default` profileを基準にし、必要な上限だけ調整してください。

## CLI向けメモリprofile

```sh
CHIBURU_VM_PROFILE=cli rake build
```

Wasm linkerの最大メモリ指定を外し、要素数・String件数の上限を表現可能な最大値へ広げます。memory32、文字列arenaの256MiB−1、その他の固定表の制約は残ります。これはメモリ方針の切り替えだけで、CLI入口の`app.call(ARGV)`やnative版の実装ではありません。
