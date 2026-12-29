[English](development.md)

# 開発と検証

Chiburu 本体を変更するときの手順です。アプリのビルド手順は [Web アプリの作り方](app.ja.md) にあります。

## 回帰試験を実行する

リポジトリのルートから実行します。

```sh
nix develop .#validation
pnpm install --frozen-lockfile
rake check:regressions
```

このタスクは Ruby の基本機能、Rack の入出力、JSON、Cloudflare D1 と Access などを確認します。個別のタスクは `rake -T check` で確認できます。

ソースからのビルドには CRuby 4.0 の実験的機能 `Ruby::Box` を使います。Nix の開発環境では `RUBY_BOX=1` が設定されます。Ruby から直接コンパイラを呼ぶ場合も、プロセスの起動前に設定してください。

| 確認したい動作 | タスク |
| --- | --- |
| ファイルの読み込み、初期化、IR への変換 | `rake check:file_bodies check:native_rite` |
| ソース編集後の再リンク、条件式の再コンパイル、記号実行の再開、再解析と再初期化 | `rake check:incremental` |
| 動的に定義したメソッドの Wasm と CRuby での動作 | `rake check:core` |
| C 拡張と Wasm 互換実装 | `rake check:extension_adapters` |
| Rack とのクエリデコードの差分、GET、組を受け取る Ruby ブロック | `rake check:query_host` |
| フォームと JSON の多相的な値、HTTP メソッドの上書きを CRuby と照合 | `rake check:polymorphic_dispatch` |
| Rack のフォーム解析、`rack.input` の遅延転送と再読み込み | `rake check:multipart_host` |
| [ヘッダーの委譲、文字列のループ、メソッドの転送](../validation/request-delegates/check.rb) | `rake check:request_delegates` |
| Wasm の最適化と分岐の合流 | `rake check:optimizer` |
| 最適化の規則を有限の入力で検査する | `rake 'check:tlc[optimizations]'` |
| 最適化の前提とコストの関係を証明する | `rake check:tlaps` |
| Articles API と Sinatra ブログのリリースビルドと HTTP 応答 | `rake check:box_sinatra` |
| 両アプリで `request_field_names` を省いた場合のビルドと HTTP 応答 | `rake check:sinatra_open_headers` |
| Worker の起動、Wasm インスタンスの共有とリクエストの分離 | `rake check:request_gc` |

`check:box_sinatra`、`check:sinatra_open_headers`、`check:request_gc`、`check:tlc`、`check:tlaps` は `check:regressions` とは別に実行します。最後のタスクには別途 TLAPS が必要です。[最適化で何が減り、何が増えるか](optimization-models.ja.md) に、規則を一つ選んで検査し、結果を読む手順があります。

## ビルドの途中を確認する

ビルドへの入力と各工程の出力は [アーキテクチャ](architecture.ja.md#ビルドの流れ) で確認できます。

| コマンド | 確認できるファイル |
| --- | --- |
| `rake app:prepare` | `BUILD_DIR/app-prepare/manifest.json`。アプリの入口と、`.ru` ファイルの場合に生成する Rack の登録コードを確認できます。 |
| `rake prepare` | `BUILD_DIR/prepared.json`。初期化した状態と解析に渡す入力。 |
| `rake static:release` | `BUILD_DIR/static/release/`。配布する Wasm と JavaScript。 |

各コマンドに `APP` と `BUILD_DIR` を指定します。[Ruby コンパイラのソース配置](ruby-compiler-layout.ja.md)

### ソースを編集しながら Wasm で確認する

`rake static:edit` は、同じプロセスで複数回ビルドするローカル確認用のタスクです。ブログの Gem を[インストール](../examples/sinatra-blog/README.ja.md#ビルド)した後、リポジトリのルートで実行します。

```sh
APP="$PWD/examples/sinatra-blog/config.ru" BUILD_DIR="$PWD/examples/sinatra-blog/build" \
  CHIBURU_URI_HOST=1 CHIBURU_BUILD_OPTIONS="$(ruby -r./validation/native_release \
    -e 'puts JSON.generate(NativeReleaseCheck.options("sinatra-blog"))')" \
  rake static:edit
```

初回は初期化、解析、Wasm 生成を一通り実行します。`chiburu.edit ready` が出たら、例えば `views/index.erb` の見出しを編集して保存し、タスクを起動した端末で Enter を押します。標準入力 1 行につき 1 回更新し、EOF で終了します。別の端末で生成物を読み直すと変更を確認できます。

```sh
node validation/check_sinatra_blog.mjs examples/sinatra-blog/build/incremental/static/release
```

| 表示 | 処理 |
| --- | --- |
| `unchanged` | 入力ファイルの内容と、解析で参照したパスの存在条件が同じです。 |
| `relinked` | 変更した Ruby を再コンパイルするか、該当するテンプレートの生成処理を再実行します。差分が指定可能な値だけなら、Wasm の文字列インポートを更新します。 |
| `recompiled` | 変更した条件式だけを記号実行し、対応する Wasm 関数を更新します。 |
| `resumed` | 変更したメソッドやブロックに到達したときの状態を復元し、影響を受ける経路の記号実行をやり直します。 |
| `reanalyze` | 再利用の前提が崩れた場合や、テンプレートから生成される処理が変わった場合に、保存した初期化結果を使って解析とコード生成をやり直します。 |
| `rebuild` | 初期化中に通ったコード、依存ファイルの集合、遅延ロードの順序などが変わりました。新しいプロセスで起動し直すため、次の `ready` を待ちます。 |
| `invalid` | 編集した Ruby をコンパイルできません。直前の生成物を保持するので、修正して再度 Enter を押します。 |

例えばブログの `app.rb` で、投稿時の `inserted.changes == 0` を `inserted.changes < 1` に変えると、挿入結果の取得とエラー応答の生成を再利用します。`valid_field?` の `text.bytesize <= max_bytes` を `text.bytesize + 1 <= max_bytes` に変えると、上限と同じバイト数の入力も拒否するようになります。上の検証コマンドは元の上限での成功を期待するため、この変更を元に戻してから実行してください。

メソッドの呼び出しや書き込みも追加できます。例えば投稿ルートの `redirect path, 303` の直前に `headers "x-edited" => "yes"` を追加すると、投稿が成功したときだけレスポンスにヘッダーが付きます。

Rust のコンパイラは初回の制御フローグラフと、編集可能な呼び出し地点のスタック、ヒープ、型情報を保持します。編集ごとに初回の状態から分岐します。影響を受ける呼び出し地点から、例外経路を含めて記号実行を再開します。新しいブロックから編集対象のメソッド内の変数を参照できます。保存済みの外側のフレームから取り込む変数が変わると、再初期化が必要になることがあります。編集を取り消してコンパイラへの入力が初回と一致すれば、元の Wasm を再利用できます。

メソッド内の途中から再開するには、そこまでの命令とオペランドが一致し、変更した区間に別の入口がなく、後続で読むレジスタが保持されている必要があります。条件を満たさない場合は、呼び出し地点まで戻ります。初期化時のメソッド定義や引数の変更、観測済みのソース位置の移動などでは、再解析や再初期化が必要になります。

複数のメソッドを同時に編集しても、実行経路が独立している場合はそれぞれの途中から再開できます。例えば、あるルートに 1 行追加すると、それ以降のルートで例外が起きたときに表示する行番号も変わります。コンパイル済みの呼び出し先に渡すバックトレース用の情報は、新しいソースマップからファイル名と行番号を更新します。解析中に Ruby がソース位置を読み取っていた場合は、該当する処理の再解析が必要になることがあります。

変更した区間を抜けると、メソッド内や呼び出し元の保存地点で、残りの命令、ソース位置、後続が読む値、到達可能なオブジェクトと例外処理の状態を照合します。複数の分岐が合流して型検査などの結果が失われても、編集区間への入口から合流点までの全経路が読み取り専用なら、入口で成立していた条件を照合に使えます。必要な入力が一致し、その先で編集対象を再び呼ばない経路は、初回のグラフに接続できます。変更区間で生成した外部呼び出しはそのまま実行されます。例えば、DB の書き込みに渡した値が変わっても、その結果を使い終えた後の応答処理を再利用できる場合があります。追加したヘッダーのように後続が参照する値が異なる間は、解析を続けます。

`resumed` は、変更箇所の手前から記号実行を再開できたことを示します。後続の再利用も確認するには、`CHIBURU_EDIT_TRACE=1` を付けて起動します。`build/incremental/static/compile.log` の `edit rejoin` に、初回のグラフに戻った命令位置と接続先が記録されます。

例えば、投稿ルートに `title.bytesize;` を挿入して結果を使わなければ、変更区間の入口にあった継続にそのまま戻れることがあります。全経路でこれが成立し、新しく保存した読み取り結果も後続から参照できないと確認できれば、初回の Wasm を再利用します。ログには `edit wasm original graph` と記録されます。入力のダイジェストと解析の記録を更新し、リテラルなどは今回の値でリンクします。

初回の状態に戻した直後に同じ編集をやり直す場合に備えて、最後に生成したリンク前の成果物を 1 件保持します。コンパイラの入力、依存ファイル、編集内容がすべて一致するときは記号実行を省き、成果物を検証して再リンクします。

Wasm 生成では、小さな関数の型付き命令列が初回と一致する場合に生成済みの命令と参照位置を再利用します。大きな関数の構文木は保持しません。モジュールの一致判定には全関数の順序、命令、オペランドを区別できる比較用のデータを残します。リテラルのアドレスは編集後の配置で決め直します。関数が 1 リクエストで高々 1 回しか呼ばれないという判定は、リクエストの入口からすべての呼び出し地点までの制御フローを照合して再利用します。名前解決後は、符号化した命令、ローカル変数宣言、引数の型が一致すれば関数内の命令配置を再利用できます。文字列のインポート名やデータの内容だけが変わる場合は該当セクションを差し替えます。最終的なモジュールにはリクエストの隔離処理と Wasm の検証を適用します。

`CHIBURU_EDIT_TRACE=1` では、`edit wasm fragments`、`edit wasm proofs`、`edit wasm layouts` に再利用件数と対象件数が記録されます。`proofs` は式の配置と一時変数の受け渡しの 2 段階で記録されます。`edit wasm relinked literals` はコードセクション全体を再利用したことを示します。

初回からリクエスト処理に使う一部の UTF-8 文字列と整数引数を未確定の値として扱います。整数の比較を独立した関数にするときは、呼び出し側には結果が真偽値であることだけを伝え、両方の分岐を解析しておきます。編集時は mrbc の命令列を照合し、入力の取得、分岐の合流先、式の外の命令やソース行が保たれていれば、式の内部だけを再解析できます。

- 対象は整数 2 個を受け取る比較です。整数リテラル、`+`、`-`、`*`、`==`、`<`、`<=`、`>`、`>=` と、同じ入力で閉じる `&&`、`||` の組み合わせを扱います。途中の計算も含め、すべての呼び出しで整数範囲に収まることと、組み込みメソッドが使われることを確認します。
- 対象は 1 式あたり 64 命令までです。同じメソッドの複数の式を変更できますが、命令数を変えられるのはそのうち 1 か所です。新しい読み書きや例外経路はメソッド単位で扱います。初期化中やコード生成中に実行した本体を変更した場合は再初期化します。

条件式の後ろに正規表現リテラルがある場合、リテラルの内容、並び順、ソース行が同じなら、開始列が動いても元の呼び出しとの対応を保ちます。正規表現そのものを変えた場合は再初期化します。

再解析では、遅延ロードの各段階の記録を、同じ読み込みが要求された時点で順に復元します。再利用の範囲はそのセッション内に限ります。ビルド設定や処理系を変更したらタスクを起動し直してください。

このタスクは WasmGC と JavaScript String Builtins を使う静的 AOT 向けです。Wasm の検証とリクエストごとの状態分離は維持し、サイズ削減用の最適化の一部と JavaScript の圧縮を省きます。確認用の成果物は配布用より大きくなることがあります。出力先は `BUILD_DIR/incremental/static/release/` です。配布時は `rake static:release` で `BUILD_DIR/static/release/` を作成してください。ブログの Worker は配布用ディレクトリを参照します。

## ホスト文字列

[Ruby 文字列のアーキテクチャ](strings.ja.md) では、JS 参照と Wasm のバイト列の使い分け、妥当性の検査、HTTP 応答までの流れを説明します。リクエストと文字列を受け渡す内部インターフェースを共有するため、`app.wasm` と `app.mjs` は同じビルドのものを一緒に配布してください。

生成された `app.mjs` の `instantiate(bytes)` は、必要な WebAssembly JavaScript String Builtins と文字列定数を有効にします。自分で Wasm モジュールをコンパイルして再利用する場合は、コンパイル時に両方を指定します。

```js
const module = await WebAssembly.compile(bytes, {
  builtins: ["js-string"],
  importedStringConstants: "wasm:js/string-constants",
});
const app = await instantiate(module);
```

Cloudflare Workers で Wasm を ES モジュールとして読み込む場合は、[サンプルの設定](../examples/hello/cloudflare.config.ts)と同じく `wasm_esm_integration_builtins` を有効にします。対応していない環境向けには、ビルド時に `CHIBURU_JS_STRINGS=0` を指定すると文字列をバイト列だけで扱えます。

`rake check:host_strings` は標準構成と、線形メモリを使う JS 参照あり・なしの構成で、結果を CRuby と比較します。参照を使う構成では、バイト列への書き出しがどの操作で起きたかも検証します。

## WasmGC でのインスタンス共有

`rake static:release` は単独で動作する `static-aot` アプリを標準で WasmGC 向けにビルドします。生成した `app.mjs` の `instantiate` に同じ `WebAssembly.Module` を渡すと、異なるサービスを渡しても同一のインスタンスを使えます。バイト列から起動する場合は、返されたアプリを再利用します。

この構成では線形メモリも可変グローバルも使いません。生成した JS は Rack の呼び出しごとに [RubyState](architecture.ja.md#ruby-の実行状態とホストの分離) を作り、サービスを別の引数で渡します。Ruby オブジェクトはリクエスト専用の GC 配列内に配置し、参照にはその配列内のオフセットを使います。JS 文字列は[リクエスト内の GC フィールド](strings.ja.md#wasmgc-での文字列の保持)に `externref` として保持します。標準の String Builtins と文字列定数には上記と同じコンパイル設定が必要です。`CHIBURU_JS_STRINGS=0` を併用すると、インスタンスを共有したままバイト列のみで実行できます。どちらもホストとのバイト列の転送や配列拡張時のコピーが発生します。

`release.json` の `request_storage` は `wasm-gc`、`mutable_globals` は空配列になります。`host_operations` は WIT 操作の一覧です。そのうち、外部サービスへのアクセスが必要な操作を `external_operations`、渡されたデータを処理する操作を `library_operations` に記録します。標準の D1 接続と multipart の解析には JSPI が必要です。

`rake check:request_gc` は、記事 API の Worker が最初の `fetch` の前にインスタンスを一つ作り、並行するリクエストごとに異なる RubyState を使うことを workerd で確認します。D1 の応答順を入れ替えた場合の再開処理や、Sinatra ブログでの Access 認証情報の分離も検証します。

WasmGC を使えない環境では、ビルド時に `CHIBURU_REQUEST_GC=0` を指定します。線形メモリを使い、リクエストごとにインスタンスを生成します。JS 文字列を使うかどうかは `CHIBURU_JS_STRINGS` で独立に指定できます。VM と連携する構成では線形メモリを維持します。`CHIBURU_REQUEST_GC=1` を明示すると、WasmGC を使えない実行方式が必要なときにビルドが失敗します。
