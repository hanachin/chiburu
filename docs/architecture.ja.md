[English](architecture.md)

# アーキテクチャ

Chiburu はビルド時に Ruby アプリの初期化を済ませます。その状態から公開した入口を解析し、Cloudflare Workers やブラウザーで読み込める Wasm と JavaScript を作ります。

## ビルドの流れ

以下は、Hello、記事 API、Sinatra ブログ、WANI のエスケープとスライド分割の例が使う `static-aot` の流れです。リポジトリのルートで `APP` と `BUILD_DIR` を指定して `rake static:release` を実行します。

```mermaid
flowchart TD
    Source["Ruby ソース・Gem・config.ru"]
    Source -->|mrbc| Code["RITE バイトコード"]
    Code -->|Ruby に変換| Init["CRuby の Ruby::Box で初期化"]
    Init -->|クラス・オブジェクト・メソッド| State["core.json + application.json"]
    State --> Snapshot["prepared.json"]
    Input["入口ごとの入力条件"] --> Snapshot
    Snapshot -->|Chiburu.run| Rack["Rack 環境を渡して call を呼ぶ"]
    Snapshot -->|Chiburu.export| Text["UTF-8 文字列を渡してブロックを呼ぶ"]
    Rack --> Analyze["Rust で記号実行"]
    Text --> Analyze
    Analyze -->|登録済みファイルの追加ロード| Init
    Init -.->|必要なときに fork| Generator["Ruby でコードを生成"]
    Analyze -.->|既知の引数とハッシュのキー| Generator
    Files["アプリのデータファイル"] -.-> Generator
    Generator -.->|生成したメソッドを mrbc で変換| Analyze
    Analyze --> Plan["Plan — 式・分岐・副作用"]
    Plan --> Emit["Wasm 生成と最適化"]
    Emit --> App["app.wasm"]
    Host["ホスト実装・WIT 契約"] --> JS["app.mjs"]
    JS --> Release["static/release/"]
    App --> Release
```

Chiburu は `mrbc` で各ファイルをコンパイルし、リンクしたバイトコードを Ruby に変換して `Ruby::Box` 内で初期化します。共通コアは `core.json` に、初期化済みのアプリは `application.json` に保存します。アプリのコードだけを変更した場合は共通コアを再利用できます。

`prepared.json` は、これらの情報に入口の入力条件を加えた中間ファイルです。静的ビルドでは、命令の形式と順序、関数 ID と参照先を検証し、初期状態をそのまま Rust の解析器に渡します。Ruby 側で各命令の索引や依存関係のハッシュを作るのは、Ruby で IR を操作する場合に限ります。

[入口の検証](../src/application.rs)では、初期化で保存したオブジェクトと Ruby の基本クラスを確認します。`Chiburu.run` では Rack のアダプターも検証し、HTTP メソッドやパスなどを実行時の入力とします。`Chiburu.export` では、保存したブロックの `self` と捕捉した変数を復元し、文字列一つを実行時の入力とします。

二つの入口は記号実行、特殊化、Wasm 生成を共有します。最上位に戻ったところで、Rack の応答か、JS に返す文字列かを判定します。[WANI の例](../examples/wani)では、同じ Ruby メソッドを両方の入口から別々にビルドして比較できます。

解析中に `autoload` 登録済みの定数を読むか、コード生成器が登録済みのファイルを `require` すると、[ビルド処理](../compiler/ruby/build/pipeline.rb)が[元の Box で初期化を続けます](../compiler/ruby/capture/project_capture.rb)。未コンパイルのソースは `mrbc` を通して追加します。別のビルドで Box が必要になった場合は、保存した順にロードし、オブジェクト番号を再現するために各段階でグラフを走査します。リンクは最後に一度だけ行います。

ロードで中断した解析パスからも、[メソッドが読み書きするフィールドやリクエスト環境のキー](../src/load_hints.rs)を取り出します。追加ロードで定義が変わると、[記録した呼び出し関係を逆にたどり](../compiler/ruby/capture/load_dependencies.rb)、影響を受けるメソッドの情報を除きます。[リンカー](../compiler/ruby/capture/native_release.rb)は Box 内のオブジェクトに同じ番号を割り当て、リンカー自身が作るオブジェクトとは番号を分けます。配列は同一性に加えて要素の参照も照合します。

これらの情報とメソッド境界の候補を初期値にして、更新後のアプリの入口から型と副作用を検証します。リクエスト環境に書き込む例外は、クラスや原因の構造から新しい解析で使う番号を割り当て直します。テンプレートだけが変わり、初期状態やコンパイラの設定が同じ場合も、保存した候補から解析を始めます。

[命令列の解析結果](../src/machine/capture.rs)はメソッドやブロックごとに保持します。RITE ファイル内の配置だけが変わっても、制御フローや基本ブロックの操作はそのまま使えます。内側のブロックが読み書きする変数が変わる可能性があるため、子孫の命令列が変わると親のレジスタの生存性を調べ直します。

[副作用のない呼び出しの結果](../src/pure_summaries/capture.rs)は、呼び出しの条件と読み取った値が一致すれば、特殊化の順序が変わっても利用できます。結果が定数に畳み込まれても、呼び出し元はその依存関係を引き継ぎます。

同じビルド中は、解析器が[解析の確定したメソッド本体](../src/recursive_methods/restart.rs)もメモリに保持します。たとえば再帰メソッドを解析した後で定数のロードが必要になった場合、入口から同じ呼び出しに到達すると、[本体が参照した定義やオブジェクト](../src/load_hints/inputs.rs)を更新後の状態と照合します。見つからなかったメソッドや定数の検索結果も対象です。引数の表現やヒープの状態など、特殊化に使った前提も確認します。

ファイルが加わると、リンクした命令列の中でメソッドの番号が変わることがあります。[定義名と子ブロックの位置から移動先を探し](../src/load_hints/links.rs)、命令列、字句スコープ、コアの呼び出し先、`defined?` などのソース位置を照合します。番号だけが変わった場合は、そのまま解析結果を使えます。[初期化時に生成したメソッド](../compiler/ruby/capture/native_release.rb)には、同じ初期化セッションを通して共通のソース名を付けます。再コンパイルで一時ディレクトリが変わっても、同じ位置の問い合わせを照合できます。問い合わせの引数と検索結果は引き続き検査します。

再帰メソッドより先に別の呼び出しが増えると、特殊化した関数や式の番号もずれます。本体内の参照は先頭の仮引数と関数を基準に[付け替えます](../src/recursive_methods/restart/relocate.rs)。リクエスト本文など呼び出し元と共有する式は、演算と入力、格納に関する情報が一致するものを探します。先に解析した別の関数を参照する場合は、今回のパスでその本体を検証して復元済みであることも確認します。[式の追加は保留](../src/expr/relocate.rs)し、呼び出し先まで検証できた時点でまとめて反映します。

定義の対応が一意に決まらない場合、呼び出し元の値を照合できない場合、生成器の実行に依存する場合などは、その関数群を再解析します。ホストの行の型契約が変わると解析器を再起動します。メソッド本体はビルドをまたいで保存しません。

コード生成器が `LoadError` を捕捉して別の実装を試す場合、失敗箇所までの命令と実際の読み込み履歴を照合します。文字列リテラルと読み込み済みファイルの `require` だけを経て依存先が見つからなかったときは、生成器だけを再実行して次の候補を調べます。途中に書き込みや例外ハンドラーがある場合は、そこまでの変更を反映した状態からアプリを再解析します。

点線は[コード生成の部分評価](mruby.ja.md#コード生成の部分評価)です。ブログでは、ルートを解析する過程で必要なビューが分かります。ビルド時にコード生成で読んだファイルを記録します。記事データとレイアウト用のブロックを生成済みメソッドに渡すのは実行時です。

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

[スケジューラー](type-analysis.ja.md#分岐した経路をいつ再開するか) は、合流点に先に着いた経路を待たせます。別の位置から同じメソッドを呼ぶ場合にも、条件分岐の展開前に入力を集め、後続から区別できない経路ごとに解析を共有します。経路ごとに値が違っても、その値を共通の後続処理に引数として渡せる場合があります。

メソッドをまたぐときは、呼び出し先がどの値を使うかも調べます。たとえば、委譲先が `@status` を読み取る前に必ず上書きするなら、元の値が違っていても同じ関数を使える場合があります。[メソッド境界の型解析](type-analysis.ja.md#メソッド境界で必要な情報を求める)では、レシーバーと引数をたどって読み書きの条件を呼び出し元へ伝え、関数を共有できるか判定します。

## Wasm の生成と配布サイズ

型解析で決まったリクエスト処理を Wasm の関数に変換します。たとえば、引数の型に応じて同じ Ruby メソッドから複数の関数ができることがあります。関数の本体が同じなら一つにまとめ、定数など一部だけが異なる場合は、その値を引数で渡すと小さくなるかを調べます。

リクエスト環境を読むメソッドでは、一つの特殊化に多数の分岐が残ることがあります。実行エンジンが一度にコンパイルする関数を小さく保つため、[制御フローの分割](../src/cfg_structure.rs)で大きな非巡回グラフを入口が一つの領域に分けます。[領域間の呼び出し](../src/recursive_wasm.rs)では元の引数を渡し、後続の領域が返す値や例外をそのまま返します。ループを含む本体や、復帰時に一時変数を復元する再帰関数はこの分割の対象外です。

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

例えば、条件分岐の左右から別々の関数を経由して同じ継続に入る場合、呼び出し箇所が二つあっても、リクエスト中に継続を実行するのは一度だけかもしれません。[呼び出し経路の解析](../src/wasm_temporaries/request_paths.rs)でこれを確認できれば、継続内で一度だけ評価する式のキャッシュを省けます。その継続の中で読み書きが完結する値は、分岐より前から引数で渡す必要もありません。

共有する後続処理の入力と出力には、通常は Wasm の引数と戻り値を使います。引数は `RubyState` とホスト用の参照を含めて最大 1,000 個です。[一時変数の受け渡し](../src/wasm_temporaries/transfer.rs)では、この上限や戻り値の上限を超える分の i32 だけをリクエスト専用の領域に置きます。呼び出す直前に書き込み、呼び出された関数は入口でローカル変数に取り込みます。戻り値は逆の手順で渡します。呼び出しの途中でその領域に依存しないため、入れ子の呼び出しでも同じ領域を再利用できます。必要な広さは一度に退避する最大個数で決まります。

### 関数の共有とサイズの比較

名前解決後、[resolved.rs](../src/wasm_compact/resolved.rs) は AST を数値インデックス付きの命令に変換します。[generated.rs](../src/wasm_compact/generated.rs) は定数畳み込み、同一関数の共有、インライン化、不要な引数の削除を行います。[families.rs](../src/wasm_compact/families.rs) は特殊化した関数の間で処理を共有する方法を比較します。

[src/wasm_compact/](../src/wasm_compact/) は命令、分岐先、ローカル変数、エンコード済みの断片を関数ごとに保持します。最適化の候補間で変更のない関数を共有し、命令を書き換えた箇所の位置情報を更新します。サイズの比較には可変長整数やセクション長を含むバイト数を使います。

同じ定数の組を返す複数の `return` や、同じブロックにその値を渡す[分岐](../src/wasm_compact/exits.rs)では、値を積む処理を出口に集めます。整数定数や同じ型の呼び出し先だけが少数の箇所で異なる[関数](../src/wasm_compact/variants.rs)は、どの処理を選ぶかを引数で受け取り、本体を共有できます。元の呼び出しに対応する分岐だけを実行するため、他の分岐にある書き込みや例外は発生しません。

[命令列の共有](../src/wasm_compact/outline.rs)では、条件分岐の途中から始まる区間も比較します。たとえば、何段かの検査を通過すると値を返し、失敗すると外側のブロックに抜ける処理です。区間内で必要なオペランドを用意でき、外への分岐がスタック上の値を渡さない場合、共有関数は通常の結果に加えて出口番号と各経路の続きで必要な変数を返します。呼び出し側は変数を書き戻してから、出口番号を元の分岐先に対応付けます。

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
    participant W as Worker
    participant A as 生成 JS
    participant R as Ruby（WasmGC）
    participant D as D1
    W->>A: isolate 起動時に instantiate
    A->>R: 共有インスタンスを作成
    C->>W: HTTP リクエスト
    W->>W: 必要な認証と Origin の検査
    W->>A: app.fetch に Request と今回の bindings を渡す
    A->>R: new_ruby_state
    R-->>A: RubyState の参照
    A->>R: wit_call で Rack 入力、状態、ホスト参照を渡す
    R->>R: ルートを選び、入力条件を検査
    opt 遅延転送の対象ヘッダーを初めて参照
        R->>A: request-header にキーと照会方法、RubyState を渡す
        A-->>R: 有無または値を同期的に返す
    end
    opt deferBody を指定し、本文が必要になった場合
        R->>A: fetch-body に RubyState を渡す
        A->>A: 上限まで読み、超過したらキャンセル
        A-->>R: 本文の範囲を RubyState に設定
    end
    opt JSON を解析する場合
        R->>A: フレームの位置、長さ、RubyState
        A-->>R: 同じ状態に結果を書き込む
    end
    opt D1 を使う場合
        R->>A: WIT 経由でクエリを依頼
        A->>D: 今回のバインディングで SQL を実行
        Note over A,R: 本文や D1 の待機中も別の RubyState で実行できる
        D-->>A: 結果
        A-->>R: 元の RubyState で再開
    end
    R-->>A: ステータス、ヘッダー、本文のバイト列と文字列参照
    A-->>W: Fetch の Response
    W-->>C: HTTP 応答
```

[記事 API](../examples/articles-api/worker.mjs) は `app` を isolate 内で共有し、呼び出しごとに D1 を渡します。パスの解釈、メディア型の判定、応答の内容は Ruby が決めます。[生成 JS](../build/rack_http.mjs) が Fetch と Rack の間でヘッダーを変換し、HEAD、204、205、304 では応答本文を省きます。HTTP 応答のバイト列は転送済みフレームの範囲をそのまま使い、文字列参照がある場合はその位置に組み込みます。

標準の WasmGC 構成で `request_field_names` を省略すると、生成 JS はリクエスト開始時のヘッダーを保持します。入力契約で検査する項目などは最初に渡し、それ以外の HTTP ヘッダーは Ruby が参照した時点で同期的に取り出します。`env.key?(key)` は有無だけを問い合わせます。`env[key]` で取り出した文字列は RubyState ごとに保持し、同じキーをリテラルで読んでも同じオブジェクトを返します。送信元を制限する場合は、[記事 API の例](../examples/articles-api/same-origin.mjs)のように Worker がアプリを呼ぶ前に判定します。

Ruby に渡すヘッダーによって、Rack がリクエストをどう解釈するかも変わります。例えば `Rack::Request#scheme` は `Forwarded` や `X-Forwarded-Proto` を参照します。公開 URL のスキームやホストを判断に使う場合は、Worker が `app.fetch` を呼ぶ前に、信頼できない転送ヘッダーを取り除くか、信頼するプロキシが設定した値に置き換えます。`request_field_names` で渡す項目を限定して除外する方法もあります。遅延転送自体はヘッダーの出所を検証しません。

標準の WasmGC 構成では、`deferBody: true` を指定すると [本文の取得待ち](../src/fetch_input.wat)を RubyState に記録します。アダプターは同じ参照にストリームを対応させます。コンパイル後の処理が本文を必要とすると JSPI で中断し、一度だけ読み取ります。未使用ならストリームをロックしません。入力のサイズ検査を Ruby の実行前に済ませる方法は[アプリの設定](app.ja.md#http-本文を読むタイミング)を参照してください。

Cloudflare はリクエストを受けてから新しい isolate を起動することもあります。この場合、初回応答にはモジュールの評価時間も含まれます。インスタンスの作成は [Worker の起動時間の上限](https://developers.cloudflare.com/workers/platform/limits/#worker-startup-time)に含まれます。

文字列演算を使うモジュールは、エンジンの `wasm:js-string` と文字列定数を[コンパイル時に解決](development.ja.md#ホスト文字列)します。連結の途中では Wasm のローカル変数や引数に `externref` を保持します。

### Ruby の処理をホストに委譲できる条件

Rack のクエリ解析、multipart 解析、URI のデコードは、Ruby のメソッド探索が終わってから[委譲の可否を判定](../src/host_delegation.rs)します。コンパイラは見つかったメソッドと子ブロックの命令列を[参照用の定義](../src/contracts/delegated_methods.json)と照合します。正規表現はソースのパスに依存する識別子を正規化し、登録位置、オプション、文字コード、式展開の有無を確認します。

各処理に固有の条件もあります。たとえば [URI](../src/uri_host.rs) では、公開メソッドの定義が一致していても、内部の `_decode_uri_component` や変換表が差し替えられていれば通常の Ruby 解析を続けます。`CHIBURU_URI_HOST=1` は URI の直接呼び出しを委譲の候補にします。Rack のクエリ解析はこの設定にかかわらず URI のデコーダーを照合します。

条件がそろうと、[共通の呼び出し生成処理](../src/host.rs)が WIT の定義から引数の型を決め、引数と結果のフィールド順を確認します。ホストが返した値を使ってブロックを呼ぶ順序、例外を送出する位置、Rack の入力位置の更新は Wasm 側で扱います。

委譲先の WIT が `result<T, E>` の `E` にレコードを指定すると、[Wasm 側のデコーダー](../src/wasm_host.rs)は成功・失敗のタグに従って該当する側のフィールドだけを読みます。失敗時にも Ruby アダプターが実行を再開し、必要な状態を更新してから例外を送出できます。ホストが契約外の値を返した場合や Promise を拒否した場合は、このレコードを作らず呼び出し自体が失敗します。

### クエリのデコードと Ruby ブロックの実行

**ビルド時**に、[コンパイラ](../src/rack_query.rs)は `each_query_pair` と `unescape` の実装、区切り文字と上限値を確認します。標準の区切り文字 `&` とデコーダーを使い、列挙メソッドの戻り値を使わない場合に、[JS のデコーダー](../compiler/ruby/host/query-service.mjs)を呼ぶコードを生成します。呼び出し側の Ruby ブロックは[通常の反復処理として解析](../src/host_each.rs)し、Wasm にコンパイルします。

**リクエスト時**に `request.GET` が初めて `tags%5B%5D=Ruby&tags%5B%5D=A+B` を読む例です。Wasm はクエリ全体について [`query.parse`](../compiler/ruby/host/query.wit) を 1 回呼びます。JS が返す 2 組のキーはどちらも `tags[]` です。`[]` を配列への追加と解釈するのは Wasm 側の Rack です。

WasmGC では、[アダプター](../build/request_gc.mjs)がどの標準実装を使うかを RubyState ごとに記録します。標準のパーサーで入力が空なら、[生成した Wasm](../src/wasm_host.rs) は引数を検査した後、組を入れる空の配列をその場で毎回作り、エラーには nil を返します。Rack は通常どおりリクエストに結果を保存します。パーサーを差し替えた場合は空の入力も渡し、独自の戻り値や例外を扱います。

```mermaid
sequenceDiagram
    participant J as JS（Worker と app.mjs）
    participant W as Wasm（Rack とアプリ）
    J->>W: QUERY_STRING を含むリクエスト
    W->>W: request.GET から parse_nested_query を呼ぶ
    W->>J: query.parse（入力バイト列、エンコーディング、上限値）
    J->>J: バイト数、文字コード、項目数を検査
    alt 上限超過
        J-->>W: err（エラーメッセージ）
        W->>W: 列挙前に QueryLimitError を送出
    else デコード結果
        J->>J: 項目を分割し、+ と % をデコード
        J-->>W: ok（順序付きの組、デコードエラーの有無と内容）
        loop 読み取れた組を順に処理
            W->>W: ブロックにキーと値を渡し、入れ子を展開
        end
        W->>W: 保留中のエラーを送出、または結果を保存
    end
```

デコードエラーがあるときも、JS はその手前までの組を返します。Wasm がそのエラーを送出するのは、ブロックがすべての組を処理し終えた場合だけです。先に起きた `break`、`return`、例外が優先されます。

| 同じ入力を受け取る Ruby メソッド | Wasm 側で得られる結果 |
|---|---|
| `parse_query_pairs` | `[["tags[]", "Ruby"], ["tags[]", "A B"]]` |
| `parse_query` | `{"tags[]" => ["Ruby", "A B"]}` |
| `parse_nested_query` | `{"tags" => ["Ruby", "A B"]}` |

ブロックの作用が空の配列に `[key, value]` を順に追加するだけなら、コンパイラはホストから届いた組をそのまま使い、コピー用のループを省きます。`parse_query_pairs` がこの例です。

### Rack フォームの処理

フォームでは、JS と Wasm の間を二種類のデータが通ります。HTTP で届いた**元の本文**は、[アダプター](../build/request_gc.mjs)がリクエストごとに保持します。JS のパーサーから Rack に渡すのは、**出現順を保ったキーと値の組**です。どの項目を配列や Hash に展開するかは、Wasm にコンパイルした Rack が決めます。

次の図は、WasmGC と JS 文字列を使うアプリで、64 バイト以上の本文を初めて `form_pairs` で解析する場合です。JS の二つの列は同じ Worker 内の処理です。

```mermaid
sequenceDiagram
    participant R as Rack（Wasm）
    participant A as アダプター（JS）
    participant P as パーサー（JS）
    A->>R: new_ruby_state、入力領域を確保
    A->>R: defer_body で長さと末尾を記録してフィールドを転送
    A->>R: wit_call でアプリを実行
    R->>R: form_pairs が形式と読み取り位置を確認
    R->>A: borrow-body で引数に使う範囲を指定
    R->>A: WIT の parse を呼び出す
    A->>A: 保存した本文の該当範囲を引数としてコピー
    alt URL エンコード形式
        A->>P: query.parse
        P-->>A: バイト列の組と不正な入力の情報
    else multipart
        A->>P: multipart.parse に Rack の上限も渡す
        P->>P: ヘッダーを検査し、必要なら Request.formData()
        break multipart の解析に失敗
            P-->>A: 失敗の種類、メッセージ、消費バイト数
            A-->>R: 同じ RubyState に失敗レコードを返す
            R->>R: 消費分だけ入力を進め、Ruby で例外を送出
        end
        P-->>A: テキストの組と読み取り後の位置
    end
    A-->>R: 同じ RubyState に結果を返す
    opt multipart
        R->>R: Ruby で rack.input の読み取り位置を進める
        R->>R: parse_multipart が rack.tempfiles を設定
    end
    R->>R: 組をキャッシュし、POST で入れ子を展開
```

WIT は Wasm と JS がやり取りする引数と戻り値の型を定めます。フレームは、その値を受け渡すためのバイト列です。`borrow-body` は[アダプター内部の操作](../build/request_text.mjs)で、[サービスの呼び出し](../build/request_services.mjs)に先立って元の本文の範囲を引数フレーム内の 4 バイトの長さ欄に結び付けます。JS はこの範囲をコピーしてパーサーに通常のバイト列として渡します。

| 境界 | 渡すもの | 受け取る側の処理 |
|---|---|---|
| HTTP → [Rack の入口](../compiler/ruby/host/application.rb) | 環境フィールドと本文 | `env` を組み立て、読み取り位置を持つ `rack.input` を作る |
| Rack → [query.parse](../compiler/ruby/host/query.wit) | 現在位置から読んだ文字列、エンコーディング、サイズと項目数の上限 | [JS](../compiler/ruby/host/query-service.mjs) が上限を検査し、`+` と `%` をデコードする。`flag` と `flag=` はそれぞれ値なしと空文字列になる |
| Rack → [multipart.parse](../compiler/ruby/host/multipart.wit) | Content-Type、Content-Length、本文、開始位置、サイズと項目数の上限 | [JS](../compiler/ruby/host/multipart-service.mjs) が境界文字列と UTF-8 を検査し、テキスト項目を取り出す |
| JS → Rack | 重複を保った組 | `form_pairs` が結果を保存し、`POST` が名前を展開する。`params` は `GET.merge(POST)` で同名の値を上書きする |

multipart では、Wasm にコンパイルした Rack の `Rack::Multipart.parse_multipart` が `env` から入力、ヘッダー、設定を読みます。標準設定で `Parser.parse` に項目の組を求める場合、[Ruby アダプター](../compiler/ruby/host/multipart.rb) が本文の解析を JS に依頼します。JS は読み取り後の位置と項目の組を返します。アダプターは位置の差だけ `input.read` で進め、Rack の `MultipartInfo` を組み立てます。`parse_multipart` はその `tmp_files` を `env["rack.tempfiles"]` に代入し、`params` を呼び出し元に返します。

本文のバイト転送を遅らせても、Rack は全項目を順に解析します。アプリが `params["title"]` だけを読む場合も同じです。`title=ok&unused=%ZZ` は `form_pairs` でデコードに失敗します。`title=ok&unused=1&unused[]=2` は組の列挙には成功し、`POST` が同じ名前に文字列と配列を割り当てようとした時点で例外になります。

たとえば次の 65 バイトを URL エンコード形式で送ると、Rack は元の文字列を `env["rack.request.form_vars"]` に保存します。

```text
tags%5B%5D=Ruby&tags%5B%5D=Wasm&title=%E6%B2%96%E7%B8%84+%26+Ruby
```

```ruby
request.form_pairs # => [["tags[]", "Ruby"], ["tags[]", "Wasm"], ["title", "沖縄 & Ruby"]]
request.POST       # => {"tags" => ["Ruby", "Wasm"], "title" => "沖縄 & Ruby"}
```

同じリクエストで `form_pairs` を再度呼ぶと、Rack は保存済みの組を返します。[本文の転送と再読み込み](strings.ja.md#rack-の入力本文)では、この例でどのバイトが Wasm に渡るかを追います。[フォームの互換性](ruby-compatibility.ja.md#rack-のフォーム)には、末尾の NUL やファイル項目の扱いをまとめています。

### Ruby の実行状態とホストの分離

標準の [WasmGC 構成](development.ja.md#wasmgc-でのインスタンス共有)では、[ホスト](../build/request_gc.mjs)が同じ Wasm インスタンスを共有します。`new_ruby_state()` はサービスや HTTP 入力を受け取らず、[RubyState](../src/wasm_compact/request_gc/state.rs) を生成します。この GC 構造体が、コンパイル後も実行時に必要な Ruby の状態をまとめます。ルートからは次のデータに到達できます。

- Ruby オブジェクトのデータと入出力フレームを置くバイト配列
- JS 文字列を使う場合の[型付き参照フィールド](strings.ja.md#wasmgc-での文字列の保持)
- ヒープの割り当て位置、標準サービスの使用フラグ、本文の読み込み待ち、転送を保留した本文の開始位置と長さ、Rack の入口を一度だけ通すためのフラグ

[バイト配列の初期容量](../src/wasm_compact/request_gc.rs)はアプリごとに決まります。コンパイラは、初期データとゼロで埋める作業領域を含むヒープ開始位置に入力用の余裕を加え、4 KiB 単位に切り上げます。割り当てが容量を超えると、必要な末尾位置と現在の容量から拡張先を決め、16 KiB 単位で確保します。本文などの大きな入力も一度の拡張で収まります。バイト配列と文字列参照の索引は同じ RubyState 内で拡張され、既存の位置は変わりません。バイト配列の上限は 64 MiB です。

`app.mjs` は Rack の呼び出しごとに新しい状態を作り、`wit_call(p, n, state, host)` に渡します。`host` は、このアプリが使う外部サービスだけを渡す `externref` です。たとえば記事 API では D1、Sinatra ブログでは D1 と Cloudflare Access が入ります。外部サービスを使わない場合は `null` を渡します。RubyState にこの参照を保存するフィールドはありません。D1 の待機中は JSPI が呼び出しを中断し、再開するときに同じ状態とホストの組み合わせを引き継ぎます。

[コンパイラ](../src/wasm_compact/request_gc.rs)は、各操作に必要な引数を呼び出し元に伝えます。たとえば正規表現の照合と D1 への問い合わせは、どちらも JavaScript で実装でき、WIT フレームで結果を返します。照合には渡されたデータだけで足ります。問い合わせにはその呼び出しに許可されたデータベースへのアクセスが必要です。

| Wasm 内の処理 | 追加の引数 |
|---|---|
| 純粋な計算、標準 String Builtins | なし |
| ヒープ操作、本文の取得、[文字列の転送](strings.ja.md#string-の操作と入出力)、正規表現、JSON、URI、クエリ、multipart の処理 | `state` |
| 現在時刻の取得など、スカラー値を返す外部サービス | `host` |
| D1、Access、タイムスタンプなど、WIT フレームで結果を返す外部サービス | `state` と `host` |

このほかに、非公開の関数間で多数の一時変数を引数として渡し、戻り値を同じ変数に書き戻す場合があります。すべての呼び出しで対応を確認でき、最初の呼び出しでゼロを渡して結果を捨てる変数は、[WasmGC 配列](../src/wasm_compact/request_gc/frames.rs)にまとめられます。呼び出しをまたいで同じ値を転送する変数ごとに、引数と戻り値の受け渡しで省けるバイト数と、配列の読み書きで増えるバイト数を見積もります。配列にまとめても縮まないと見込んだ変数は個別に渡します。同じ順序で複数の要素を読み出す処理や書き戻す処理は、連続していて途中に他の命令がなければ共有できます。配列は呼び出しの起点ごとに作り、RubyState に保存しません。ビルドは個々の値を渡す場合と比較して、Wasm が小さくなるときに配列を使います。

関数テーブルは生成後に変わりません。間接呼び出しでは元の引数と戻り値の型が同じ候補をまとめ、全候補に `state` を渡します。その中に外部サービスを使う関数がある場合だけ、同じ型の候補と呼び出し側に `host` を追加します。

[JS のアダプター](../build/request_gc.mjs)は、実行中の RubyState の参照をキーにして、WIT フレームの読み書き、HTTP 応答の組み立て、ライブラリの実装を引き当てます。`options.services` でライブラリを差し替えても、その実装を使うのは該当する呼び出しだけです。外部サービスは Wasm の引数を通じて[呼び出し先](../build/request_services.mjs)に直接渡します。

WasmGC の出力では、引数を追加した後の関数型を、実際に使うものだけ登録します。複数の値を返すブロックも同じ型の表を使います。バイト配列の読み書きは、命令に記録したオフセットを使って境界検査を共有します。たとえば文字列ヘッダーの長さを繰り返し読む場合は、オフセットを固定した関数を短いインデックスで呼べる位置に置きます。

### 外部サービスの接続

[組み込みの定義](../runtime/host/services.json)と[アプリ側の定義](app.ja.md#アプリ独自の外部サービスを接続する)で、WIT のインターフェースに Ruby のクラス、JS の生成関数、接続先のキー、中断の有無を対応付けます。[契約の読み込み](../build/external_services.rb)で引数の順序、結果の型、インポート名を決めます。[解析器](../src/host.rs)は同じ引数で外部サービスを繰り返し読んでも、各呼び出しを別のイベントとして記録します。アプリ側でも `row_maps` を宣言できます。`codec` の指定は組み込みの定義に限ります。

[配布処理](../build/external_services.mjs)は最終 Wasm のインポートから JS アダプターを選びます。未使用のインターフェースは配布物に入らず、JSPI の要否にも影響しません。`options.services` で使用する操作をすべて差し替えた場合は、標準の生成関数を呼ばず、接続先も読みません。非同期の実装に差し替える場合は `asyncHost: true` を指定します。標準実装が同期的でも外部サービスは明示的な引数として渡します。

アプリは `call(env)` で入力を受け取り、Rack の応答を返します。D1 を使うときは、Ruby の呼び出しを JavaScript が受け取り、D1 の結果を Wasm に返します。

D1 と[名簿の例](../validation/host-services/directory.json)は共通の `row_maps` を使います。[ビルド時](../build/row_map.rb)に WIT からフィールドの順序と型を取り出し、キーと値の選び方を宣言と照合します。[解析器](../src/row_map.rs)は選択される値の型とキーがない場合の `nil` を伝搬します。[格納先の選択](../src/wasm/field_storage.rs)では定数キーの読み出ししか観測されない場合に必要な値だけを保持し、行の書き換えや動的なキーを扱う場合には行ごとに Hash を作ります。

#### 列レイアウトの共有と転送表現の特殊化

WasmGC では、JS アダプターと Wasm がリクエストごとに操作単位で転送形式を選びます。複数行のリストでは、[JS 側](../build/request_rows.mjs)がアダプターの返したレコードから、Ruby の値を復元するためのフレームを直接組み立てます。各列ではタグが選んだ値だけを転送します。先頭行と列の構成が変わった行では、列数と各列のキー、タグも送ります。キー、順序、タグが直前の行と一致するときは、列数の位置に `0xffffffff` を書き、キーとタグを省きます。

たとえば D1 の 2 行は、概念的には次のように渡ります。

```text
2
  2           "id" 1 7   "title" 2 "Hello"
  0xffffffff         8             "World"
```

[Wasm 側](../src/wasm_host.rs)はこのリスト内でだけ列と格納先の対応を再利用します。共有するのは列レイアウトで、各行の値は独立しています。1 MiB の上限には、省略したフィールドや参照渡しの文字列も公開 WIT での長さで算入します。

線形メモリでの実行、単一行、`share_layout: false`、`options.services` で差し替えた操作、共有用のビットを割り当てられない操作、通常の Wasm 直接呼び出しでは公開形式を使います。どちらの形式でも Ruby には同じ内容の Hash が渡ります。

線形メモリを使う構成では、Worker はコンパイル済みの Wasm モジュールを再利用します。[ホストとの接続処理](../compiler/ruby/host/binding.mjs) は、インポート名と WIT の引数の並びをモジュールごとに一度だけ照合します。各リクエストでは、そのリクエストのサービスを接続して Wasm インスタンスと[文字列の参照表](strings.ja.md)を作ります。

### RubyState とオブジェクトの寿命

`static-aot` では、1 回の Rack 呼び出しが 1 回の Ruby プログラムの実行に相当します。**初期化イメージに残ったオブジェクトは、その RubyState の実行が終わるまで生存します。** 同じオブジェクトを指す参照には、リクエスト中の変更が同じように見えます。D1 の応答待ちで中断しても寿命は続きます。正常終了でも例外終了でも、次の呼び出しは初期化イメージから始まります。

たとえば、初期化中に `cache[key] = parser` として `ObjectSpace::WeakMap` に登録したとします。イメージに残った組は、ほかに `parser` を指す参照がなくても、同じキーで引けば同じオブジェクトを返します。キーを別の WeakMap から取得した場合も同様です。[型解析](type-analysis.ja.md)は、この性質を利用して初期化時のキャッシュを読みます。回収でキャッシュが空になることを前提にしたコードは CRuby と結果が異なる場合があります。

これは Ruby から観測できる寿命の規則です。コンパイラは不要なオブジェクトを省略し、必要なものだけを[リクエスト内で実体化](../src/saved.rs)できます。リクエスト中に作ったオブジェクトも、その実行の終了とともに破棄できます。WasmGC が実際に領域を回収する時点はエンジンが決めます。

`GC.start` は `nil` を返し、回収を強制しません。`ObjectSpace.define_finalizer` が受け取ったコールバックは、初期化用の Ruby プロセスでも、リクエストの実行中や終了時にも呼びません。外部リソースの解放など、必ず実行したい後処理は `ensure` に書きます。[Ruby の対応範囲](ruby-compatibility.ja.md)も参照してください。

- [Web アプリの作り方](app.ja.md)
- [Cloudflare D1 の使い方](cloudflare-d1.ja.md)
- [ビルド途中の確認方法](development.ja.md#ビルドの途中を確認する)
