[English](architecture.md)

# アーキテクチャ

Chiburu はビルド時に Ruby アプリの初期化を済ませます。その状態を使ってリクエスト処理を解析し、Cloudflare Workers で読み込める Wasm と JavaScript を作ります。

## ビルドの流れ

以下は、Hello や記事 API が使う `static-aot` の流れです。リポジトリのルートで `APP` と `BUILD_DIR` を指定して `rake static:release` を実行します。

```mermaid
flowchart TD
    Source["Ruby ソース・Gem・config.ru"]
    Source -->|mrbc| Code["RITE バイトコード"]
    Code -->|Ruby に変換| Init["CRuby の Ruby::Box で初期化"]
    Init -->|クラス・オブジェクト・メソッド| State["core.json + application.json"]
    State --> Snapshot["prepared.json"]
    Input["リクエストの入力条件"] --> Snapshot
    Snapshot --> Analyze["Rust で call を記号実行"]
    Analyze --> Plan["Plan — 式・分岐・副作用"]
    Plan --> Emit["Wasm 生成と最適化"]
    Emit --> App["app.wasm"]
    Host["ホスト実装・WIT 契約"] --> JS["app.mjs"]
    JS --> Release["static/release/"]
    App --> Release
```

Chiburu は `mrbc` で各ファイルをコンパイルし、リンクしたバイトコードを Ruby に変換して `Ruby::Box` 内で初期化します。共通コアは `core.json` に、初期化済みのアプリは `application.json` に保存します。アプリのコードだけを変更した場合は共通コアを再利用できます。

`prepared.json` は、これらの情報にリクエストの入力条件を加えた中間ファイルです。解析では、HTTP メソッドやパスなど、リクエストが来るまで決まらない値を扱います。その値に応じて動作するコードを Wasm にします。

`BUILD_DIR/static/release/` に配布ファイルができます。`app.wasm` は Ruby の処理を実行し、`app.mjs` は Worker の HTTP 入出力と Wasm をつなぎます。`release.json` には、選ばれた実行方式などのビルド情報が入ります。

Gemfile と Ruby ソースをどう統合し、初期化の結果を Rust に渡すかは、[Chiburu が mruby を使うところ](mruby.ja.md) で解説します。

[リクエスト処理の型解析](type-analysis.ja.md) では、Rust が初期化済みの状態と入力条件から、Wasm に残す処理をどう決めるかを解説します。

## ビルド時に決められることと実行時に残すこと

[記事 API](../examples/articles-api/app.rb) の `ArticlesAPI#unmatched` で、GET と HEAD 以外のリクエストを扱う経路を追います。初期化時に `COLLECTION` は `"/api/articles"` に決まります。[入力設定](../examples/articles-api/build-options.json) から、`PATH_INFO` は必ず UTF-8 文字列だと分かります。

```ruby
path = env["PATH_INFO"]
return json_error(405, "method_not_allowed", "GET, HEAD, POST") if path == COLLECTION
```

```mermaid
flowchart TD
    Known["初期化時の定数 COLLECTION"] -->|既知の文字列| Compare["path == COLLECTION"]
    Field["入力条件 PATH_INFO"] -->|型は String、内容は未知| Compare
    Compare --> Test{"経路の条件から結果が決まるか"}
    Test -->|はい| One["成立する経路をたどる"]
    Test -->|いいえ| Both["Plan に比較と分岐を残す"]
    Both -->|一致| Reject["405 を返す"]
    Both -->|不一致| Detail["詳細パスの判定へ"]
```

[World::lookup](../src/world.rs) は初期化後のメソッド定義を検索します。[組み込み操作の検査](../src/admission.rs) を通れば、文字列の比較方法をビルド時に選べます。比較の結果まで決まるかは別の問題です。[記号実行](../src/symbolic.rs) では、先行する条件で結果を絞り込めないとき、両方の経路を調べ、リクエストごとに必要な判定を [Plan](../src/plan.rs) に記録します。

メソッドをまたぐときは、呼び出し先がどの値を使うかも調べます。たとえば、委譲先が `@status` を読み取る前に必ず上書きするなら、元の値が違っていても同じ関数を使える場合があります。[メソッド境界の型解析](type-analysis.ja.md#メソッド境界で必要な情報を求める)では、レシーバーと引数をたどって読み書きの条件を呼び出し元へ伝え、関数を共有できるか判定します。

## Wasm の生成と配布サイズ

型解析で決まったリクエスト処理を Wasm の関数に変換します。たとえば、引数の型に応じて同じ Ruby メソッドから複数の関数ができることがあります。関数の本体が同じなら一つにまとめ、定数など一部だけが異なる場合は、その値を引数で渡すと小さくなるかを調べます。

```mermaid
flowchart TD
    Plan["Plan"] -->|lower| AST["関数ごとの wast AST"]
    AST -->|名前解決| Ops["数値インデックス付き命令"]
    Ops --> Share["定数畳み込み・関数共有"]
    Share -->|通常時の ReleasePlan| Final["ローカル変数の統合・分岐の最適化"]
    Share -->|Binaryen 利用時| File["application.wasm"]
    File -->|wasm-opt| Candidates["最適化候補"]
    File -->|比較用| Trial["候補ごとに命令を保持して圧縮"]
    Candidates --> Trial
    Trial -->|採用した命令列| Final
    Final -->|グローバル変数と入出力を検証| Deploy["app.wasm"]
```

### 命令の生成

[src/wasm.rs](../src/wasm.rs) の `lower` は、関数ごとに `wast` の抽象構文木（AST）を組み立てます。定型的な命令列には [compiler/wasm-templates/](../compiler/wasm-templates/) のマクロを使います。マクロはコンパイラのビルド時にテンプレートを Rust の命令生成コードに展開します。

[src/wasm_commands.rs](../src/wasm_commands.rs) は命令の生成時に、関数呼び出し、変数の参照、制御命令の位置を記録します。[src/function_locals.rs](../src/function_locals.rs) は到達しない関数や未使用のローカル変数を取り除きます。[src/wasm_temporaries/](../src/wasm_temporaries/) は呼び出し関係を使って式の計算結果の保存先を決めます。

### 関数の共有とサイズの比較

名前解決後、[resolved.rs](../src/wasm_compact/resolved.rs) は AST を数値インデックス付きの命令に変換します。[generated.rs](../src/wasm_compact/generated.rs) は定数畳み込み、同一関数の共有、インライン化、不要な引数の削除を行います。[families.rs](../src/wasm_compact/families.rs) は特殊化した関数の間で処理を共有する方法を比較します。

[src/wasm_compact/](../src/wasm_compact/) は命令、分岐先、ローカル変数、エンコード済みの断片を関数ごとに保持します。最適化の候補間で変更のない関数を共有し、命令を書き換えた箇所の位置情報を更新します。サイズの比較には可変長整数やセクション長を含むバイト数を使います。

たとえば、同じ処理を複数の場所から一つの関数に切り出すと、重複したコードを省けます。その一方で、リクエストがその箇所を通るたびに関数呼び出しが加わります。[最適化で何が減り、何が増えるか](optimization-models.ja.md) では、ビルド中の解析量、配布サイズ、リクエストごとの処理量を分けて考えます。

### 配布用モジュールの選択

通常の静的ビルドでは `ReleasePlan` が生成した命令を保持し、ローカル変数の統合や分岐の最適化に使います。Binaryen を使う場合は、元のモジュールと `wasm-opt` が生成した各候補をそれぞれ Rust で最適化し、サイズを比較します。候補ごとに一度読み込んだ命令を保持するため、選んだ候補に対してそのまま最適化を続けられます。

配布時には、実行時に変更できるグローバル変数を検査し、識別用のエクスポートを除きます。ビルドは Wasm の形式と、ホストとの入出力に使うインポートとエクスポートを検証します。

| 確認したい情報 | `BUILD_DIR` からの相対パス |
| --- | --- |
| 生成した関数とローカル変数 | `static/compiled/manifest.json` の `emission_optimization` と `function_locals` |
| 最適化の候補と採否 | `static/compiled/app.compaction.json` |
| インターフェース検証に使う中間モジュール | `static/compiled/application.wasm` |
| Worker に配布するモジュール | `static/release/app.wasm` |

## Worker がリクエストを処理する流れ

```mermaid
sequenceDiagram
    participant C as クライアント
    participant H as Worker / app.mjs
    participant W as app.wasm
    participant D as D1
    opt WasmGC（isolate の初期化時に一度）
        H->>W: 共有インスタンスを作成
    end
    C->>H: HTTP request
    alt WasmGC（標準）
        H->>W: new_ruby_state()
        W-->>H: RubyState の参照
        H->>W: Rack の入力、RubyState、今回のホスト参照を渡す
    else 線形メモリ
        H->>W: リクエスト専用インスタンスを作成
        H->>W: Rack の入力を渡す
    end
    W->>W: コンパイル済みの call を実行
    opt WasmGC で JSON を解析する場合
        W->>H: 位置、長さ、RubyState を渡す
        H-->>W: 同じ RubyState に結果を書き込む
    end
    opt D1 を使う場合
        W->>H: WIT 経由でクエリを依頼
        H->>D: 今回の D1 バインディングで SQL を実行
        Note over H,W: WasmGC では待機中も別の RubyState で実行できる
        D-->>H: 結果
        H-->>W: 結果を渡す
    end
    W->>W: 本文を含む応答のバイト数を確認
    opt 本文に JS 上の文字列がある場合
        W-->>H: 文字列の参照と挿入位置
    end
    W-->>H: ステータス・ヘッダー・残りのバイト列
    H-->>C: HTTP response
```

[記事 API](../examples/articles-api/worker.mjs) は Worker のモジュール直下で `await instantiate(wasm)` を実行します。最初の `fetch` が呼ばれる時点で、共有インスタンスは作成済みです。`fetch` 内で同じモジュールと今回の D1 バインディングを渡すと、ホストはインスタンスを再利用します。RubyState は Rack の呼び出しごとに作成します。

Cloudflare はリクエストを受けてから新しい isolate を起動することもあります。この場合、初回応答にはモジュールの評価時間も含まれます。インスタンスの作成は [Worker の起動時間の上限](https://developers.cloudflare.com/workers/platform/limits/#worker-startup-time)に含まれます。

文字列演算を使うモジュールは、エンジンの `wasm:js-string` と文字列定数を[コンパイル時に解決](development.ja.md#ホスト文字列)します。連結の途中では Wasm のローカル変数や引数に `externref` を保持します。

### Ruby の実行状態とホストの分離

標準の [WasmGC 構成](development.ja.md#wasmgc-でのインスタンス共有)では、[ホスト](../build/request_gc.mjs)が同じ Wasm インスタンスを共有します。`new_ruby_state()` はサービスや HTTP 入力を受け取らず、[RubyState](../src/wasm_compact/request_gc/state.rs) を生成します。この GC 構造体が、コンパイル後も実行時に必要な Ruby の状態をまとめます。ルートからは次のデータに到達できます。

- Ruby オブジェクトのデータと入出力フレームを置くバイト配列
- JS 文字列を使う場合の[型付き参照フィールド](strings.ja.md#wasmgc-での文字列の保持)
- ヒープの割り当て位置や、Rack の入口を一度だけ通すためのフラグ

`app.mjs` は Rack の呼び出しごとに新しい状態を作り、`wit_call(p, n, state, host)` に渡します。`host` は、このアプリが使う外部サービスだけを渡す `externref` です。たとえば記事 API では D1、Sinatra ブログでは D1 と Cloudflare Access が入ります。外部サービスを使わない場合は `null` を渡します。RubyState にこの参照を保存するフィールドはありません。D1 の待機中は JSPI が呼び出しを中断し、再開するときに同じ状態とホストの組み合わせを引き継ぎます。

[コンパイラ](../src/wasm_compact/request_gc.rs)は、各操作に必要な引数を呼び出し元に伝えます。たとえば正規表現の照合と D1 への問い合わせは、どちらも JavaScript で実装でき、WIT フレームで結果を返します。照合には渡されたデータだけで足ります。問い合わせにはその呼び出しに許可されたデータベースへのアクセスが必要です。

| Wasm 内の処理 | 追加の引数 |
|---|---|
| 純粋な計算、標準 String Builtins | なし |
| ヒープ操作、[文字列の転送](strings.ja.md#string-の操作と入出力)、正規表現、JSON、URI、クエリ、multipart の処理 | `state` |
| 現在時刻の取得など、スカラー値を返す外部サービス | `host` |
| D1、Access、タイムスタンプなど、WIT フレームで結果を返す外部サービス | `state` と `host` |

関数テーブルは生成後に変わりません。間接呼び出しでは元の引数と戻り値の型が同じ候補をまとめ、全候補に `state` を渡します。その中に外部サービスを使う関数がある場合だけ、同じ型の候補と呼び出し側に `host` を追加します。

[JS のアダプター](../build/request_gc.mjs)は、実行中の RubyState の参照をキーにして、WIT フレームの読み書き、HTTP 応答の組み立て、ライブラリの実装を引き当てます。`options.services` でライブラリを差し替えても、その実装を使うのは該当する呼び出しだけです。外部サービスは Wasm の引数を通じて[呼び出し先](../build/request_services.mjs)に直接渡します。

WasmGC の出力では、引数を追加した後の関数型を、実際に使うものだけ登録します。複数の値を返すブロックも同じ型の表を使います。バイト配列の読み書きは、命令に記録したオフセットを使って境界検査を共有します。たとえば文字列ヘッダーの長さを繰り返し読む場合は、オフセットを固定した関数を短いインデックスで呼べる位置に置きます。

アプリは `call(env)` で入力を受け取り、Rack の応答を返します。D1 を使うときは、Ruby の呼び出しを JavaScript が受け取り、D1 の結果を Wasm に返します。

線形メモリを使う構成では、Worker はコンパイル済みの Wasm モジュールを再利用します。[ホストとの接続処理](../compiler/ruby/host/binding.mjs) は、インポート名と WIT の引数の並びをモジュールごとに一度だけ照合します。各リクエストでは、そのリクエストのサービスを接続して Wasm インスタンスと[文字列の参照表](strings.ja.md)を作ります。

### RubyState とオブジェクトの寿命

`static-aot` では、1 回の Rack 呼び出しが 1 回の Ruby プログラムの実行に相当します。**初期化イメージに残ったオブジェクトは、その RubyState の実行が終わるまで生存します。** 同じオブジェクトを指す参照には、リクエスト中の変更が同じように見えます。D1 の応答待ちで中断しても寿命は続きます。正常終了でも例外終了でも、次の呼び出しは初期化イメージから始まります。

たとえば、初期化中に `cache[key] = parser` として `ObjectSpace::WeakMap` に登録したとします。イメージに残った組は、ほかに `parser` を指す参照がなくても、同じキーで引けば同じオブジェクトを返します。キーを別の WeakMap から取得した場合も同様です。[型解析](type-analysis.ja.md)は、この性質を利用して初期化時のキャッシュを読みます。回収でキャッシュが空になることを前提にしたコードは CRuby と結果が異なる場合があります。

これは Ruby から観測できる寿命の規則です。コンパイラは不要なオブジェクトを省略し、必要なものだけを[リクエスト内で実体化](../src/saved.rs)できます。リクエスト中に作ったオブジェクトも、その実行の終了とともに破棄できます。WasmGC が実際に領域を回収する時点はエンジンが決めます。

`GC.start` は `nil` を返し、回収を強制しません。`ObjectSpace.define_finalizer` が受け取ったコールバックは、初期化用の Ruby プロセスでも、リクエストの実行中や終了時にも呼びません。外部リソースの解放など、必ず実行したい後処理は `ensure` に書きます。[Ruby の対応範囲](ruby-compatibility.ja.md)も参照してください。

- [Web アプリの作り方](app.ja.md)
- [Cloudflare D1 の使い方](cloudflare-d1.ja.md)
- [ビルド途中の確認方法](development.ja.md#ビルドの途中を確認する)
