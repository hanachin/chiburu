[English](host-backends.md)

# HostのURL別バックエンド

Chiburuは、外部処理を小さなHost APIへ分離します。アプリが使うURLだけを配布物へ入れるため、VMはRubyの制御とデータ処理に集中できます。

## 組み込み資源

| 機能 | Ruby API | 動作 |
|---|---|---|
| Rack | `Host.read("rack://env")` | HTTP入力を受け取る |
| Rack | `Host.write("rack://response", response)` | HTTP応答を返す |
| JSON読込 | `Host.read("json://value", text)` | JSONをRuby値へ変換する |
| JSON生成 | `Host.read("json://text", value)` | Ruby値をJSONへ変換する |
| D1 | `Host.read("d1://sql", query)` | SELECT結果を読む |
| D1 | `Host.write("d1://sql", query)` | INSERTまたはUPDATEを実行する |
| D1 | `Host.delete("d1://sql", query)` | DELETEを実行する |
| Regexp | `/pattern/`, `Regexp.new` | HostでUTF-8文字列を照合する |

Regexpリテラルはビルド時にJavaScript向けへ変換します。動的な`Regexp.new`は要求内でpatternを登録します。必要な場合だけRegexp用RubyコードとHost処理を含めます。

`Time`はWeb標準の時計とcalendar処理へ接続します。時刻機能を使わないアプリには、この接続を含めません。

RubyからURLを指定してHostの処理を呼びます。処理を追加する場合は`host/`へJSを置きます。中央のswitchやVMの変更は不要です。

```ruby
value = Host.read("json://value", '{"name":"沖縄","score":1.5}')
text = Host.read("json://text", value)
```

`json://value`はJSON文字列をRuby値にします。`json://text`はRuby値をJSON文字列にします。どちらも`read`です。JSON互換のnil、真偽値、数値、String、Array、StringキーのHashを扱います。StringはUTF-8です。Symbolキーと任意のRubyオブジェクトには対応しません。循環参照、非有限数、不正なJSONはエラーになります。

数値はHostのJavaScript Numberを使います。整数は±(2^53−1)の範囲です。範囲外のJSON整数は精度を黙って失わないよう拒否します。小数はIEEE 754倍精度です。RubyのJSON gem全体の互換実装ではありません。

## 処理を追加する

URLのschemeをディレクトリ名、残りをファイル名にします。

| URL | ファイル |
|---|---|
| `json://value` | `host/json/value.mjs` |
| `json://text` | `host/json/text.mjs` |
| `rack://response/body` | `host/rack/response/body.mjs` |
| `example://value` | `host/example/value.mjs` |

```js
// host/example/value.mjs
export function read(context, input) {
  return {value: input, name: context.env?.NAME ?? "example"};
}
export function write(context, input) {
  context.saved = input;
  return null;
}
```

```ruby
value = Host.read("example://value", "hello")
```

`read`または`write`を名前付きexportにします。第1引数はリクエストごとのcontextです。続く引数はURL以降のRuby引数です。contextには`request`、Workersの`env`、`ctx`があります。バックエンド間でリクエスト内の状態を共有できます。別リクエストには共有されません。モジュールのグローバル変数へリクエスト状態を保存しないでください。

Host境界でRuby StringはUint8Arrayになります。テキストが必要なら`host/_shared/value.mjs`の`text`を使います。戻り値にはString、Uint8Array、Array、Objectを使えます。同期backendは通常のWasm importを使います。Promiseを返すbackendを含む成果物はJSPIでVMを中断し、完了後に再開します。

ファイル名やディレクトリ名が`_`で始まるものは共通処理用です。URLには登録しません。共通処理は相対importで読みます。登録用の中央ファイルの編集は不要です。`host/registry.mjs`はソース単体テスト用の組み込み一覧です。成果物にはビルド時に生成した一覧を使います。

## ビルドと成果物

```sh
bundle exec rake build
# 同じ処理を明示する別名
bundle exec rake dist

# Wranglerの検証用出力。デプロイしない。
pnpm exec wrangler deploy --dry-run --outdir dist/bundle
```

Rakeが最終的な`app/app.mrb`のHost呼び出しを調べ、使用URLのbackendと相対import先を`dist/`へ配置します。WASM/RITE、Worker入口、必要な共通JSも同じ場所へ配置します。`dist/host-resources.json`にURL一覧と選択理由を記録します。再ビルドで前回の不要JSを除きます。`dist/`は生成専用です。直接編集しません。

呼び出し引数へ直接書いたURL文字列を選択対象にします。変更可能な変数、実行時に組み立てるURL、動的なメソッド呼び出しなどは確定扱いにしません。その場合は全backendを残し、`mode: conservative`と未確定箇所を記録します。未登録の直接URLはビルドエラーです。

ローカル依存は拡張子付きの静的な相対import、re-export、文字列リテラルのimport()/require()で記述してください。実行時に生成するモジュールパスはコピー対象にできません。npm依存はWranglerのbundle時に解決します。配布先での依存解決前に、必要なパッケージをプロジェクトへ導入してください。

Wranglerは`dist/worker.mjs`を入口としてJSを束ねます。Wranglerのcustom buildも`bundle exec rake build`を呼びます。URLの選択はRake、JSのbundleはWranglerの役割です。`rake build`自体はWranglerを必要としません。Node用の`loadApp()`も既定で`dist/`を読みます。

Host呼び出しはfocus後のリクエスト処理に置いてください。focus前のHost呼び出しは既存のRegexp専用captureの制約があり、任意backendをビルド中に実行する機能は追加していません。
