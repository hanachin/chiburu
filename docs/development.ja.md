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
