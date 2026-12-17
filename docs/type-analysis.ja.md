[English](type-analysis.md)

# リクエスト処理の型解析

Chiburu の `static-aot` は、初期化済みの Rack アプリの `call` を起点に、**入力条件を満たすリクエストを処理するために、何を Wasm に残す必要があるか**を求めます。型解析はこの判断を行う記号実行の一部です。解析の結果として、実行時に必要な式、分岐、副作用、関数を含む `Plan` が得られます。

## Edge で型の精度が効く理由

Cloudflare Workers では、配布する Wasm のサイズ、インスタンスの初期化、リクエストごとの CPU 時間が問題になります。Ruby の全クラスのメソッド表を持ち込み、起動時に組み立てて毎回検索すると、そのすべてにコストがかかります。

そこで、ビルド時に分かるレシーバーのクラスや同一性と、初期化後の継承関係・メソッド定義を使って呼び出し先を解決します。呼び出し先が決まれば、その本体をたどったり、対応する組み込み操作に置き換えたりできます。値そのものが未知でも、型が分かれば不要な型判定や到達しない分岐を除けます。一方、呼び出しごとに専用の本体を作ると Wasm が大きくなります。どの違いが結果に影響するかを調べ、同じ処理を共有することも解析の役割です。

Ruby では初期化中にコアのメソッドも再定義できます。[src/admission.rs](../src/admission.rs) の `Contracts::intrinsic` は、使おうとする組み込み操作の前提をコアの基準データと照合します。[tests/native_guards.rs](../tests/native_guards.rs) では、未使用のメソッドだけを変更すると `Integer#+` の検査が通り、`Integer#+` 自体の本体を変更すると検査が失敗することを確認しています。

## 初期化から Wasm まで

| 段階 | 実装と役割 |
| --- | --- |
| Ruby の初期化 | [compiler/ruby/build/pipeline.rb](../compiler/ruby/build/pipeline.rb) と [compiler/ruby/capture/](../compiler/ruby/capture/) の `native_rite.rb`、`native_rite_runtime.rb` が、`mrbc` の命令列を Ruby に変換し、CRuby の `Ruby::Box` 内で初期化します。 |
| 入力の構築 | [compiler/ruby/capture/preparation.rb](../compiler/ruby/capture/preparation.rb) などが共通コアとアプリの記録をまとめます。`prepared.json` の `snapshot` には、初期化済みオブジェクト、クラス、メソッド、クロージャ、命令列の単位である IREP、リクエストの入力条件が入ります。 |
| 解析の開始 | [build/native_static_pipeline.rb](../build/native_static_pipeline.rb) が Rust の [src/main.rs](../src/main.rs) に入力と `compiler/ruby/build/native-core-baseline.json` を渡します。[src/application.rs](../src/application.rs) の `analyze_with_log` から、コアの定義やエントリを確認し、`analyze_passes`、`analyze_entry` に進みます。 |
| 記号実行 | [src/machine.rs](../src/machine.rs) が命令を進め、[src/symbolic.rs](../src/symbolic.rs) の `analyze_work` が各経路を処理します。[src/plan.rs](../src/plan.rs) の `Plan` に制御フローと関数を組み立てます。 |
| コード生成 | [src/wasm.rs](../src/wasm.rs) の `lower` から、残った制御フローを整理し、必要な式を Wasm に変換します。[Wasm の生成と配布サイズ](architecture.ja.md#wasm-の生成と配布サイズ)では、関数の共有とサイズの比較を解説します。 |

[初期化](mruby.ja.md)で Gem やアプリのトップレベルを実行するのは Ruby 側です。Rust の `Machine` はその結果を出発点に、リクエスト処理から到達する命令をビルド時に調べます。実際のリクエストをサンプリングして型を決めることはありません。

## 命令をたどるときに保持する情報

Rust の解析実装は主に [src/](../src/) 直下にあります。次のファイルは同じリクエスト処理を異なる側面から扱います。

| 読みたい情報 | ファイル | 表現 |
| --- | --- | --- |
| 呼び出し先と現在位置 | `world.rs`、`flow.rs`、`machine.rs` | `World::lookup` がメソッドを検索します。IREP のレコード ID と命令位置で処理箇所を識別します。 |
| 値と同一性 | `value.rs`、`state.rs` | `Value` は既知の整数やバイト列、保存済みオブジェクトへの参照 `Saved`、解析中に確保したオブジェクトへの参照 `Local` などを区別します。保存済みでも変更され得るため、経路ごとにヒープへの書き込みを追います。 |
| 実行時に決まる値 | `expr.rs`、`request_environment.rs`、`integer_limits.rs` | `Value::Dynamic { id, types }` は式の ID と可能な型の集合を持ちます。`Expressions::intern` は同じ式に同じ ID を与えます。`Domain` は型に加え、文字列のエンコーディング、コレクションの情報、整数の有限集合や区間などを表せます。 |
| 文字列 | `string_facts.rs`、`ascii_outputs.rs`、`heap_strings.rs` | Ruby のタグとバイト列の性質の組、経路上で分かる ASCII 制約、ヒープを経由した別名と変更を追います。 |
| 経路ごとの条件 | `branch_facts.rs`、`predicate_type_phi.rs`、`symbolic.rs` | 真偽、nil 判定、リテラルとの比較などから、その経路で成立する条件を求めます。条件を確定できなければ、成立し得る各経路を調べます。 |
| 経路の合流 | `frame_liveness.rs`、`value_join.rs`、`local_join.rs`、`return_join.rs` | 後で読むレジスタを調べ、値や戻り先をまとめます。同じオブジェクトを指す参照、書き込み、例外の違いを保てない場合は経路を分けて扱います。 |

たとえば[記事 API](../examples/articles-api/app.rb) の `ArticlesAPI#unmatched` は `env["PATH_INFO"]` を読み、`path == COLLECTION` と `path.start_with?(DETAIL)` を調べます。[入力設定](../examples/articles-api/build-options.json)では `PATH_INFO` は必須の UTF-8 文字列です。

- `COLLECTION` は初期化時に分かる `"/api/articles"` です。パスの内容はリクエストが来るまで分かりませんが、文字列として扱えるので、内容を知らずに比較処理を選べます。
- `Types` はビット集合です。必須の文字列は `BYTES`、欠落時に nil になる文字列は `OPTIONAL_BYTES`（`NIL | BYTES`）で表せます。後者では nil の可能性を除ける経路でだけ、文字列と断定できます。
- 比較結果がそれまでの条件から決まらなければ、実行時に判定する式と分岐が残ります。型が確定しても、返すステータスまで確定するとは限りません。

[Sinatra ブログ](../examples/sinatra-blog/app.rb) では、Mustermann がパラメーターの変換表を `@param_converters ||= scan_params(to_ast)` で初めて使うときに作ります。ルート登録時に `ObjectSpace::WeakMap` に保存したキーと構文木は、[RubyState の実行が終わるまで生存します](architecture.ja.md#rubystate-とオブジェクトの寿命)。[src/saved.rs](../src/saved.rs) は、読み出しに使うキーが保存済みのキーと同一のオブジェクトだと分かる場合に、その値への参照を返します。解析はその経路での書き込みを反映して構文木をたどり、変換表の作成を畳み込みます。キーが同一だと確認できない読み出しやマップ自体の変更は静的コンパイルの対象外です。

[src/memo_summaries.rs](../src/memo_summaries.rs) は、`@field ||= ...` で初回の計算を行うメソッドについて、参照した初期化済みオブジェクト、戻り値、インスタンス変数への書き込みを記録します。同じメソッド、レシーバー、引数を別の経路や解析パスで扱うとき、参照先が変わっていなければ計算結果を再利用します。計算中に作ったオブジェクトは経路ごとに復元し、戻り値と代入先が同じオブジェクトを指す関係も保ちます。入力の変更や記録できない副作用があれば、通常の解析でメソッドをたどります。

たとえば `total = 7; items.each { |s| total += s.bytesize }` では、要素数が実行時に決まっても、反復の間に引き継ぐ値は `total` 一つです。[src/arrays.rs](../src/arrays.rs) は直近の呼び出し元のローカル変数一つを仮引数に置き換え、ブロックの各正常終了時にその値を取り出します。ほかの観測可能な状態が変わらず、副作用や例外が残らなければ、`Expr::Fold` がこの値を Wasm のローカル変数で引き継ぎます。空配列では初期値が残り、`each` 自体は元の配列を返します。整数の加減算では [src/integer_limits.rs](../src/integer_limits.rs) が各反復の途中の値も含めて整数の表現範囲を検査します。増減量が整数定数か要素のバイト長に限られる直線的な加減算では、[src/wasm.rs](../src/wasm.rs) が累積値を `i64` で保持し、ループの出口で一度だけ Ruby の整数に変換します。

[文字列の解析](../src/string_facts.rs) は、UTF-8、US-ASCII、ASCII-8BIT の各タグに対して、ASCII のみ、非 ASCII を含む妥当な UTF-8、不正な UTF-8 のどのバイト列があり得るかを求めます。分岐ではこの組の和集合を取ります。たとえば `flag ? "🍓" : "\xFF".b` はどちらの枝でも `valid_encoding?` が真ですが、WIT の `string` として渡せるのは前者だけです。

解析結果は問い合わせの間だけ共有します。タグの変更と内容の変更を区別し、別名から書き換えられる場合は確定できない情報を捨てます。文字数が常にバイト数と一致すればヘッダーを読み、妥当な UTF-8 として数えられる場合は [Wasm の継続バイト集計](../src/utf8_length.wat) を使えます。未判定なら不正バイトも一文字ずつ数える走査を使います。格納先の選択は[Ruby 文字列のアーキテクチャ](strings.ja.md)を参照してください。

## メソッド境界で必要な情報を求める

[src/recursive_methods.rs](../src/recursive_methods.rs) の `native` 関数は、Ruby の命令列から切り出すコンパイル対象の関数です。C 拡張とは別の概念です。呼び出し元で本体を展開する場合も、同じ IREP に複数の関数を作る場合もあります。

1. **必要なフィールドを発見する。** [src/instance_projection.rs](../src/instance_projection.rs) はレシーバーの状態から関数に渡す部分を取り出します。[src/projection_reads.rs](../src/projection_reads.rs) の `Contracts` は IREP ごとに読み書きするインスタンス変数の経路を記録します。渡していないフィールドが必要になると、未取得の値を nil と見なさず、`NeedProjection` で経路を要求して再解析します。Rack 環境のキーについては `NeedEnvironment` で依存を集めます。
2. **関数を共有できるか判断する。** `compatible` と引数の `kinds` の比較で IREP と開始位置、レシーバーの状態、引数の種類や個数、環境、例外や非局所脱出の行き先などを照合します。同じクラスの引数でも保存済みオブジェクトの ID が結果に影響する場合があります。
3. **再帰の結果を安定させる。** 再帰呼び出しで通常の戻り値や例外の候補が広がれば、再度本体を調べます。どちらも広がらなくなった状態が不動点です。[src/native_admission.rs](../src/native_admission.rs) は呼び出し先を含めた依存関係を確認します。探索中の不完全な結果は出力しません。

不足した情報をその場で補える場合は局所的に再試行します。関数境界や共有する値の表現が変わり、解析の前提が変わった場合は `analyze_passes` がエントリからやり直します。[src/recursive_methods/restart.rs](../src/recursive_methods/restart.rs) は再利用できる関数群を依存関係から判定します。[src/pure_summaries.rs](../src/pure_summaries.rs) は副作用がないと確認できた呼び出しの結果を再利用します。

コレクションと文字列を受け取り、自分自身を直接呼ぶメソッドでは、再帰中に文字列が `nil` になったり、別名から `force_encoding` でエンコーディングが変わったりします。実行時のエンコーディングを扱う構成では、最初の呼び出しと再帰呼び出しの両方で、`nil` または元の String ヘッダーへの参照を受け取る関数を解析します。この条件で本体の安全性を確認できれば、呼び出しごとに分かっているエンコーディングが違っても関数を共有できます。

複数の呼び出しで共有するインスタンス変数は、関数への入力であると同時に書き込み先でもあります。[受け渡すフィールドの照合](../src/projection_reads.rs)では、整数の候補が異なっても、直前の読み書きから分かる現在値が解析済みの関数の入力範囲に収まり、その関数に許された書き込みがすべて呼び出し元の範囲に収まれば、同じ関数を使えます。例えば、呼び出し元が `1, 2, 3` を許し、直前に `1` が代入されていれば、`1, 2` を前提とする関数は使えます。`4` を書き込み得る関数は使えません。別名からの変更や分岐の合流で現在値が分からなくなると、この判定には頼りません。

`dispatch(error)` が `handle([error])` を呼び、両方の本体が `error.message` だけを使うとします。`error.cause` のクラスが違っても、二つのメソッドはそれぞれ同じ関数を共有できます。[src/native_arguments.rs](../src/native_arguments.rs) は、例外を直接受け取る場合と、ほかに参照のない要素数 1 の配列で受け取る場合に、原因があることだけを仮引数の型に残します。`nil` は再送出時に原因を設定できるため別に扱います。

別の例外で包んで送出したときは、呼び出し元が結果の要約を複製し、元の原因の型を当てはめます。実行時には既存の例外への参照を使います。本体が原因を読んだり、原因の型がないと書き込みの影響を判定できなかったりする場合は、具体的な型で解析し直します。

例えば `env['app.error'] = error` で引数の例外をそのまま保存するとします。エントリから呼ぶ関数が上書き前の値を必要としなければ、[解析器](../src/recursive_methods.rs)はこのセルを書き込み先として扱い、以前の例外の型が異なる呼び出しでも関数を共有できます。呼び出し元は原因の連鎖を含む具体的な型を識別するタグを渡し、関数は元の例外への参照とタグをセルに保存します。マニフェストの `forwarded_exception_stores` に対象のキーが残ります。

条件付きの書き込みや例外終了に備え、呼び出し元は以前の型と引数の型の両方を候補に残します。[通常終了の全経路で同じ書き込みを確認](../src/binding_postconditions.rs)できれば、戻った後の読み取りを引数の型に絞れます。上書き前の値を読む場合は具体的な型で解析します。関数を共有できず、既存の共有セルに例外のタグだけを追加する必要がある場合は、その呼び出しを局所的に展開して追います。

例えば `points >= 1 && points < 3` では、[src/read_predicates.rs](../src/read_predicates.rs) がレシーバーのクラスごとに `points` の呼び出し先を調べ、読み出すインスタンス変数と比較式を記録します。値は呼び出すたびに現在の状態から読みます。候補の整数すべてで式の真偽が一致すれば、その結果を使えます。サブクラスが `points` を再定義して読み出し回数を記録している場合は、通常どおりメソッドをたどります。

Sinatra のフィルターやレスポンスの処理でも、解析器は呼び出し先の Ruby コードと現在の経路で分かる値を調べます。次の条件を確認できなければ、通常どおり命令をたどります。[回帰テスト](../validation/static_core_checks.rb)では同じ処理を小さな Ruby クラスで再現し、結果を CRuby と比較しています。

| Ruby の処理 | 解析で確認する条件 | 省略または共有できる処理 |
| --- | --- | --- |
| [継承元をたどる `each`](../src/empty_iteration.rs) | 各段で参照する配列がすべて空で、ほかに副作用がない | ブロックの実行を省き、`each` の戻り値には元の配列を使う |
| [`condition && predicate(*tuple)`](../src/guarded_call.rs) | 引数を展開でき、判定が副作用なしで真偽値を返す | 短絡した経路と判定が偽になった経路の続きを共有する |
| [文字列の計算と `entries[key] = text`](../src/assignment_prefix.rs) | レシーバーの状態に依存せず文字列を計算できる | 計算部分を関数に切り出し、`entries` と `[]=` は元の呼び出し位置で実行する |

[src/runtime_classes.rs](../src/runtime_classes.rs) は、キー操作を `super` に委譲する Hash の直接のサブクラスを調べます。共有する Hash の追加の型タグは一つです。読み書きで同じキー変換を呼ぶクラスを優先し、候補を一つに絞れたときだけ割り当てます。キー変換やメソッド検索にはそのクラスの Ruby の定義を使います。

[src/heap_strings.rs](../src/heap_strings.rs) は、共有する配列や Hash、関数の引数・戻り値について、格納される文字列のエンコーディングを追跡します。読み出し時の候補を絞り込める場合は、収束後に `heap_encoding_replay` で一度だけ再解析します。新たな依存が未解決のまま残らず、再解析で確認したエンコーディングが最初に求めた範囲内に収まる場合に結果を採用します。

## 特殊化を保ったまま解析結果を再利用する

[src/admission.rs](../src/admission.rs) は、初期化時のスナップショットと IREP の集合が同じなら、組み込み操作の基準となるメソッド本体との照合結果を共有します。子 IREP と固定された呼び出し先への依存も記録し、各経路で依存先まで検証してから組み込み操作を使います。

[src/handler_flow.rs](../src/handler_flow.rs) は、例外ハンドラーに到達した経路をいったん待機させ、ほかの経路との合流を試みます。同じ経路で合流を何度も試すときは、使わないレジスタや到達不能なオブジェクトを除いた状態を再利用します。元の状態は再開用に保持します。同じハンドラーに到達しても経路ごとに参照先が異なるため、この結果は待機中の経路ごとに保存し、合流で状態が変わると破棄します。

## 成果物から実装をたどる

[記事 API のビルド](../examples/articles-api/README.ja.md#rubyを変更してビルドする)では、同じ `BUILD_DIR` の `prepared.json` と `static/compiled/manifest.json` をレコード ID で対応付けられます。たとえば次の Ruby コードで Sinatra のルーティングが依存するフィールドを確認できます。

```ruby
require "json"

dir = ENV.fetch("BUILD_DIR")
snapshot = JSON.parse(File.read(File.join(dir, "prepared.json"))).fetch("snapshot")
manifest = JSON.parse(File.read(File.join(dir, "static/compiled/manifest.json")))
record = snapshot.fetch("methods").fetch("Sinatra::Base#process_route")
p manifest.fetch("native_admission").fetch("fields").fetch("reads").fetch(record.to_s)
```

読み取り経路には `["@request", "@env"]` や `["@response", "@headers"]` が含まれます。後者はレシーバーの `@response` が指すオブジェクトの `@headers` まで読むという意味です。レコード ID はビルド間で固定されません。

`CHIBURU_STATIC_VERBOSE=1` でビルドすると、`pass_end` の `updates.environment_exception_shapes` から、環境キーごとに原因の連鎖を含む例外の型が何種類に増えたかをレコード ID で追えます。解析全体の作業量を比べるには、最後の `pass_end` の `total_instruction_visits` を確認します。マニフェストの `analysis_instruction_visits` は最終パスの値です。

| マニフェストの項目 | 読み方 |
| --- | --- |
| `execution_backend`、`entry_fallback`、`runtime_dynamic_imports` | まず実行方式を確認します。`--auto` では静的解析が処理を扱えない場合や解析予算を超えた場合に [src/returning_boundary/](../src/returning_boundary/) で別の実行方式を検討します。通常のホスト呼び出しは `host_imports` に記録されます。 |
| `native_admission` | `passes` は解析パス数、`fields.reads` と `fields.writes` は読み書きの経路です。`projection_retries` と `environment_batches` から依存を補った状況が分かります。 |
| `native_recursive_functions[]` | `record` ごとに `arguments`、`instance_projection`、`environment_dependencies`、`return_types`、`exceptions`、`fixed_point_passes` を比較できます。`forwarded_exception_cause` があれば、原因の型を呼び出し元に残した引数の添字（0 始まり）です。解析上の関数と最終 Wasm の関数は一対一に対応しません。 |
| `control_nodes` と `emitted_control_nodes`、`expression_nodes` と `live_expression_nodes` | 解析で作ったグラフと出力に必要な部分の規模を比較できます。[src/cfg_sharing.rs](../src/cfg_sharing.rs) では同一の後続処理を共有します。 |
| `wasm_bytes` | この段階の `application.wasm` のサイズです。配布サイズは後段の最適化を経た `static/release/app.wasm` で確認します。 |

小さな命令列で型判定や分岐の扱いを読むには [tests/native_guards.rs](../tests/native_guards.rs)、CRuby との比較には [validation/static_core_checks.rb](../validation/static_core_checks.rb)、再解析の集計の検証には [validation/method_reanalysis_checks.rb](../validation/method_reanalysis_checks.rb) が入口です。
