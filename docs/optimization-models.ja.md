[English](optimization-models.md)

# 最適化で何が減り、何が増えるか

Worker に配布する Wasm が小さくなっても、リクエストの処理が速くなるとは限りません。たとえば、同じ処理が8か所にあれば、一つの関数にまとめて重複を省けます。その代わり、リクエストがその処理を100回通れば、関数呼び出しが100回加わります。

Chiburu の最適化を読むときは、**ビルド中に何回調べるか、配布時に何バイト送るか、リクエストごとに何回実行するか**を分けると、効果を判断しやすくなります。

| 知りたいこと | アプリで確認するもの |
| --- | --- |
| ビルド中の解析量が減ったか | `static/compiled/manifest.json` の [`native_admission.work`](type-analysis.ja.md#解析量を確認する)。再解析を含むパス数と命令訪問数を確認します。 |
| 配布する Wasm が小さくなったか | [`static/release/app.wasm`](architecture.ja.md#wasm-の生成と配布サイズ) のバイト数。Worker 全体を比較するなら、同梱する JavaScript なども含めます。 |
| リクエストの処理が軽くなったか | 同じ入力で同じ応答が得られることを確かめ、同じ環境で実行命令数や応答時間を測ります。初回のインスタンス化と、インスタンスを再利用する場合を分けます。 |

パスは `BUILD_DIR` からの相対パスです。アプリをビルドするだけなら、以下の検証ツールを用意する必要はありません。

## 3命令を1命令にすると1バイト増える例

`1 << 30` の結果はビルド中に計算できます。これを**定数畳み込み**と呼びます。Wasm で32ビット整数を扱う場合、この式は次のように変わります。

| 変換 | Wasm の命令 | 式のサイズ | 実行命令数 |
| --- | --- | ---: | ---: |
| 変換前 | `i32.const 1` → `i32.const 30` → `i32.shl` | 5 バイト | 3 |
| 変換後 | `i32.const 1073741824` | 6 バイト | 1 |

Wasm の整数定数は、値によって必要なバイト数が変わります。ここでは命令自体が各1バイト、`1` と `30` の値が各1バイトです。計算結果の `1073741824` は値だけで5バイト必要です。したがって、変換前は `2 + 2 + 1` バイト、変換後は `1 + 5` バイトです。

この例には、確かめ方が三つあります。

- **実装で再現する。** [Rust のテスト](../src/wasm_compact/simplify_generated.rs)は短いモジュールを実際に変換し、命令が2個減り、モジュールが1バイト増えることを確認します。
- **増える入力を探す。** [TLA+ のモデル](../spec/NativeNumericFolding.tla)で演算と入力の範囲を定め、モデル検査器 TLC でその範囲を探索します。増える入力が一つあれば「必ず縮む」という予想を否定できます。
- **増える条件を証明する。** [TLAPS による証明](../spec/proofs/EncodingCosts.tla)では、2個の `i32.const` と1バイトの二項演算を1個の `i32.const` に置き換えるとき、入力の値が各1バイト、結果の値が5バイトの場合に限り、式が1バイト増えると示しています。

## ほかの規則で起きること

| 規則 | 減るもの | 増えるものと条件 |
| --- | --- | --- |
| [代入直後の読み出しをまとめる](../spec/proofs/LocalTraffic.tla) | 同じ変数の `local.set` と `local.get` を `local.tee` にすると、1命令とその添字の分だけ縮み、通過ごとに1命令減る | 型が合い、途中に別の入口がなければ、この命令対のサイズと実行命令数はどちらも増えない |
| [比較結果の変換を省く](../spec/NativeBoxedPredicate.tla) | 成功する呼び出しごとに5命令減る | 比較する定数を各呼び出し元に置く。`1073741824` を8か所で使う[実装例](../src/wasm_compact/mod.rs)では合計20バイト増える |
| [入力の異なる呼び出しで本体を共有する](../spec/NativeSharingWork.tla) | `128, 128, 2` を読む3回の呼び出しで、専用の本体が2個から1個になる | 共有のためだけに再解析すると、呼び出しと本体をそれぞれ1回と数えるモデルで、最初の5回に4回が加わる |
| [文字列の参照を必要なページだけ確保する](../spec/NativeTextPages.tla) | 未使用のページ1枚につき256個の参照枠を節約する | ページを引くために全ページ数分の参照枠が必要。全ページが使用中なら、その分だけ増える。GC の管理領域は含めない |

これらは個々の変換の性質です。後段の最適化、セクション長の変化、外部の `wasm-opt` などで最終サイズは変わります。検査結果は規則を評価する材料で、ビルド時の候補選択には使いません。

## 検査を実行して結果を読む

[検証用の開発環境](development.ja.md#回帰試験を実行する)で、リポジトリのルートから実行します。まず定数畳み込みだけを調べます。

```sh
rake 'check:tlc[numeric-folding]'
ruby -rjson -e 'p JSON.parse(File.read(ARGV[0])).dig("costs", "binary-fold")' \
  build/output/tlc/numeric-folding-tlc-summary.json
```

| 項目 | この例での読み方 |
| --- | --- |
| `bytes` | 式のバイト数の差は最小 −5、最大 +1 |
| `ops` | その式を1回評価する命令数の差は常に −2 |
| `bytes.witness` | 最大の増加を示す入力 `[1, 30, 1]` と、変換前の5バイト、変換後の6バイト。入力は左辺、右辺、左シフトかどうかの順 |

`costs` の差はすべて **変換後 − 変換前** です。最大値が正の指標には入力例 `witness` が付きます。入力の並びは各モデルの `Report` で確認できます。指標ごとの最大値が同じ入力で起きるとは限りません。

`passed: true` でもコストは増え得ます。検査では、正常な規則がモデルの性質を満たすことと、意図的に誤りを入れた規則で反例を検出できることを確認します。`costs` に集計するのは正常な規則だけです。

```sh
rake 'check:tlc[optimizations]'
rake check:tlaps
```

最初のコマンドは最適化モデルをまとめて検査します。[検査一覧](../validation/tlc-models.json)の `name`、モジュール名、グループ名でも選べます。TLC は Java を使い、初回に `tla2tools.jar` を取得してチェックサムを検証します。結果は標準で `build/output/tlc/<name>-tlc-summary.json` に保存されます。

二つ目は証明を検証します。別途 [TLAPS](https://proofs.tlapl.us/) を導入し、`tlapm` にパスを通すか、環境変数 `TLAPM` に実行ファイルのパスを指定してください。

## 証明の範囲

[証明ファイル](../spec/proofs/)にある各定理の前提が適用範囲です。

| モジュール | 成り立つ性質 |
| --- | --- |
| [`LocalTraffic`](../spec/proofs/LocalTraffic.tla) | 同じ添字の代入と読み出しをまとめたときの値とコスト |
| [`DemandWork`](../spec/proofs/DemandWork.tla) | 固定した有限集合から取り出した呼び出し先とオブジェクトの組を再登録しないとき、処理回数はその組の総数以下 |
| [`PartitionCapacity`](../spec/proofs/PartitionCapacity.tla) | 一列に各グループが最大6種類の値を持てるとき、`n` グループの和集合に含まれる値は最大 `6n` 個。探索のグループ数の下限を導ける |
| [`OptimizationLaws`](../spec/proofs/OptimizationLaws.tla) | 発見をまとめる場合と再解析する場合の訪問数の関係、インライン化と述語の変換の命令数、関数番号交換と処理の切り出しの費用式 |
| [`EncodingCosts`](../spec/proofs/EncodingCosts.tla) | i32 の二項演算の畳み込みで増える条件、固定オフセットのヘルパーの費用、文字列の参照スロット数とページ充足率の関係 |

TLC は各モデルの `Init` と `Next` で定めた有限の状態を探索します。例えば[最小分割の探索](../spec/NativePartitionSearch.tla)は、4行2列の例について、枝刈りと後戻りを行う探索結果を全256通りのラベル付けと照合します。予算を使い切った場合には部分解を返さないことも調べます。任意の行数に対する最小性はこの検査の範囲外です。

## 規則と測る単位

| 対象 | 検査グループまたはモデル | 調べる処理と指標 |
| --- | --- | --- |
| [解析の反復](../src/application.rs) | `NativeRecursiveDiscovery`、`request-discovery`、`check_analysis_algorithms_tlc` | 解析のやり直し、分岐、途中再開、ヒープ文字列、呼び出し先への需要伝搬。訪問数、パス数、必要なフィールドと見積もり |
| [入力の分割](../src/recursive_methods/input_sets/minimum.rs) | `check_graph_partition_tlc`、`check_partition_search_tlc` | 別名参照、循環、比較結果、列ごとの容量、探索予算。特殊化数、列の検査数、再解析の費用 |
| [部分評価と再開](../spec/NativePartialEvaluation.tla) | `check_pure_summaries_tlc` | 依存先の更新、割り当ての同一性、例外までの書き込みと外部呼び出しの順序 |
| [分岐の合流](../spec/NativeResidualJoin.tla) | `check_pure_summaries_tlc` | 連続する分岐のレジスタとフィールド、合流できない場合の再開位置、共通部分の訪問回数 |
| [継続の入力](../spec/NativeContinuationInputs.tla) | `check_pure_summaries_tlc` | フィールドの有無、別名経由の更新、入力の再束縛と不要な依存の排除 |
| [戻り値の観測](../spec/NativeContinuationObservations.tla)、[例外の合流](../spec/NativeHandlerInputs.tla)、[ヒープへの書き込み](../spec/NativeHeapContributions.tla) | `check_continuation_replay_tlc` | 真偽・nil・同一性の区別、到着順と例外に対応する値、凍結したコピーの到達可能性、重複や取り消しを含む書き込みの再利用。継続・ハンドラー・凍結記録・再解析の件数 |
| [副作用の後の継続](../spec/NativeEffectContinuation.tla) | `check_pure_summaries_tlc` | 外部応答の再束縛、別名から見える更新、例外時の状態、作用の回数と順序 |
| [制御移動後の継続](../spec/NativeControlContinuation.tla) | `check_pure_summaries_tlc` | 外側の変数への条件付き代入、ループで持ち越す値、例外時の更新と作用の順序 |
| [特殊化関数での再利用](../spec/NativeSpecializedContinuation.tla) | `check_pure_summaries_tlc` | 未取得のフィールドと不在の区別、読み書きの許可、更新対象と現在の引数の照合 |
| [部分評価を試す条件](../spec/NativePartialAdmission.tla) | `check_pure_summaries_tlc` | 同じ入力条件の再出現、初回の更新、探索上限と検証済みの区間に限った依存関係の照合 |
| [部分評価結果の表現](../spec/NativeResidualRepresentation.tla) | `check_pure_summaries_tlc` | 条件の安定性、別名経由の更新、文字列の同一性、文字数と途中の整数演算の範囲 |
| [ローカルな生成と書き込み](../spec/NativeLocalEffects.tla) | `check_pure_summaries_tlc` | 2回の呼び出しで、レシーバーの別名、遅延生成、書き込み前の値、参照の同一性、凍結とメソッドの上書きを照合 |
| [子オブジェクトと更新の反映](../spec/NativeStagedEffects.tla) | `check_pure_summaries_tlc` | 子から親への参照、別名を通したフィールドと Hash の読み書き、凍結済みの表への書き込みで例外が起きるまでの更新 |
| [呼び出しをまたぐ更新](../spec/NativeEffectIntervals.tla) | `check_pure_summaries_tlc` | 呼び出し後の再開、別名経由の変更、キーの不在と nil、上書きされたメソッド、凍結、例外時の順序 |
| [複数の共有先への操作](../spec/NativeOrderedEffects.tla) | `check_pure_summaries_tlc` | フィールドの変更前後の値、別名、Hash への保存順、検証に失敗したときの取り消しと例外 |
| [再解析のキュー](../spec/NativeDependencyWorklist.tla) | `check_graph_partition_tlc` | 3関数の全有向グラフで、暫定結果が空の呼び出し、例外、途中で到達する呼び出し、ヒープだけの変化を含め、全体を反復する方法と結果と本体の訪問数を比較 |
| [呼び出し元の再試行](../spec/NativeCallerRetry.tla) | `check_graph_partition_tlc` | 子の解析条件の変化と呼び出し元だけの変化を区別し、現在の引数、書き込み先、脱出先、ヒープ情報と解析回数を照合 |
| [特殊化をまたぐ区間の共有](../spec/NativeSourceIntervals.tla) | `check_graph_partition_tlc` | 2回の呼び出しの参照先、フィールド値、エンコーディング、オーバーライド、書き込み、例外と脱出先を照合。モデル内での本体数を別名関係と呼び出し先の組み合わせの数と比較 |
| [Ruby の呼び出し](../src/call_prefix.rs) | `check_ruby_shortcuts_tlc` | 読み出し、空の反復、条件付き呼び出し、引数と代入の共通部分、正規表現のトライ。省ける処理と表のサイズ |
| [配列](../src/wasm/array_tuples.rs)と[入力](../src/wasm/request_index.rs) | `check_lowering_algorithms_tlc` | 配列のコピー、名前の照合、索引のバイト数 |
| [Wasm の書き換え](../src/wasm_compact/) | `check_wasm_rewrites_tlc` | 定数、ローカル変数、スタック、不要な引数と結果、述語、インライン化。対象部分のバイト数と命令数 |
| [関数とデータの共有](../src/wasm_compact/generated.rs) | `check_wasm_sharing_tlc` | 間接呼び出し、関数の統合と並べ替え、処理の切り出し、オペランド表と不変データ。呼び出しごとの追加命令と符号長 |
| [一時変数](../src/wasm_temporaries.rs)と記憶域 | `check_wasm_storage_tlc` | 生存区間と競合、一時値の受け渡し、メモ化、再走査、制御移動時の破棄 |
| [WasmGC](../src/wasm_compact/request_gc.rs) | `check_request_gc_tlc` | RubyState とホスト引数の伝搬、文字列の遅延確保、固定オフセット。参照スロット、コード量、呼び出し時の命令 |
| [初期データ圧縮](../src/wasm_compact/packing.rs) | `check_packed_data_tlc` | 重複する LZ コピー、差分と転置、rANS とレンジ符号の1ステップ。圧縮データと復元作業 |
