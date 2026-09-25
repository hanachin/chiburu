[English](cli.md)

# 単体CLIを作る

CLIターゲットは、同じRust VMをLinux x86-64またはmacOSの実行ファイルへビルドします。
RITEを実行ファイルへ埋め込むため、実行時にRuby、Node.js、Wasmエンジン、別の`.mrb`は不要です。
Linux版はglibcとlibgcc_sなどOSの標準共有ライブラリを使います。macOS版はOSの標準ライブラリを使います。完全な静的リンクではありません。

## ビルド

従来の`rake build`はCloudflare向けのままです。`rake build:cloudflare`も同じ処理です。

```sh
CHIBURU_APP=examples/cli/echo.rb bundle exec rake build:cli
printf 'hello\n猫\n' | ./dist/cli/app
```

`CHIBURU_APP`を省略した場合は`app.rb`を読みます。入力ファイルを書き換えません。
CLI成果物は`dist/cli/app`です。Workerの`dist/worker.mjs`とWasm/RITEを上書きしません。
Workerを再ビルドしても`dist/cli/`は残ります。両方をビルドしたとき、`dist`全体には両ターゲットが含まれます。

ビルドにはRuby/Rake、mrbc、Rustとホスト向け標準ライブラリ、libmソース、Cリンカー、`strip`を使います。
CLIだけなら`wasm-opt`やWasm標準ライブラリは不要です。
`NATIVE_RUSTC`はネイティブコンパイラーの指定です。未指定なら`RUSTC`、その次に`rustc`を使います。
`NATIVE_RUST_SYSROOT`で別配置の標準ライブラリを選べます。
`CHIBURU_NATIVE_RUSTFLAGS`は追加のrustcオプションです。シェルとして実行しません。
`STRIP`でstrip実行ファイルを選べます。失敗時に既存のCLI成果物を置き換えません。

macOS上でも同じ`rake build:cli`でホストCPU向けの`dist/cli/app`を作ります。focus captureを使うため、ターゲットと同じCPU/OS上でビルドしてください。明示的にターゲットを選ぶ場合は`CHIBURU_CLI_TARGET`、出力先は`CHIBURU_CLI_OUTPUT`、レポート先は`CHIBURU_CLI_REPORT`で指定できます。

## アプリ

```ruby
class Echo
  def call(argv)
    while (s = gets)
      puts s
    end
  end
end

app = Echo.new
Chiburu.focus
Chiburu.run(app)
```

`argv`はRubyの`ARGV`に相当する文字列配列です。実行ファイル名は含めません。
空文字列、空白を含む引数、日本語、`--flag`を順序どおり渡します。オプション解析はしません。
`ARGV`定数は追加しません。引数は`call(argv)`または`Host.read("argv://")`から取得します。

`gets`は改行を含む1行を読み、EOFで`nil`を返します。最後に改行がなくてもその行を返します。
`puts`は文字列末尾にLFがなければ追加します。標準入力が閉じる前でも出力をflushします。
可変個数の引数、配列、`nil`に対応します。循環配列のRuby互換出力は対象外です。
入力と引数はUTF-8限定です。不正なUTF-8はエラーです。
`puts s while (s = gets)`ではRubyの構文上`s`がメソッドと解釈される場合があるため、例では通常の`while`を使います。

## Host ABI

| 操作 | URL | 引数 | 戻り値 |
|---|---|---|---|
| read | `stdin://` | なし | 1行のString、EOFではnil |
| read | `argv://` | なし | Array[String] |
| write | `stdout://` | Stringを1個 | nil |

`Host.write`自身は改行を追加しません。`gets`と`puts`は上記URLを使うRubyの薄い実装です。
VMのValueとtyped frameはWorkerと共通です。CLIにはJSバックエンドを含めず、RustでOSへ接続します。
未対応のURL・引数、入出力失敗はRubyのRuntimeErrorです。未処理例外はstderrへ診断を出し、終了コード1になります。
正常終了は0です。`call`の戻り値は終了コードに変換しません。

## focus

CLIでも`Chiburu.focus`までをビルド時に実行し、初期化済みのオブジェクト・定数・インスタンス変数・対応するString/Arrayを保存します。実行ファイルはその状態を復元してfocusの次から再開します。起動時の初期化呼び出しは残余mrbから除き、到達可能性・型解析によってVMの機能も再選択します。mrbを直接Rustコードへ変換する処理ではありません。

- `CHIBURU_FOCUS=auto`（標準）：対応する状態をspecialize。未対応状態は通常ビルドにfallbackし、理由を表示・記録します。
- `CHIBURU_FOCUS=required`：focusがない・未対応ならビルドを失敗させます。既存の`dist/cli/app`は保持します。
- `CHIBURU_FOCUS=off`：初期化を起動ごとに実行します。

captureもネイティブRust製で、Wasm/Nodeは不要です。focus前のHost呼び出し（stdin、stdout、argvを含む）は実行しません。入力を消費したり、ビルド時の引数を保存したり、出力を消したりしないため、その場合はfallback／requiredエラーにします。無限ループ等は5秒で打ち切ります。Hash・クロージャー等の未対応の保存状態は既存focusと同様に拒否します。コンパイラー自体の失敗はfallbackで隠しません。

```sh
CHIBURU_FOCUS=required CHIBURU_APP=examples/cli/echo.rb bundle exec rake build:cli
bundle exec ruby test/integration/test-cli-focus.rb
```

## 対応範囲

ランタイム変更時に未使用メソッドの削除を停止する安全ガードは維持しています。削除するか保守的に保持するかはfocusレポートの`reachability`に記録します。

- RITEから選択した機能だけをネイティブへコンパイルします。WasmからCへの変換は使いません。
- Hostは標準入出力と引数だけです。HTTP、JSON、RegexpのJSバックエンド、TimeのHost接続は対象外です。
- GCはありません。使い終わったVM用領域も実行中は回収しません。無期限の常駐サーバー向けではありません。
- ネイティブの追加確保量は標準32MiBで制限します。OSのRSS全体の上限ではありません。固定表・スタック・Hostの一時バッファは別です。String/Array等の件数上限も残ります。

`results/cli-build.json`にstrip前・strip後・gzip後のサイズ、Rustの版、コンパイル設定と`focus.status`・fallback理由・残余化の詳細を記録します。
`bundle exec ruby test/integration/test-cli.rb`で、echo・引数・EOF・対話入出力・エラー・単体実行を検証します。先に上記echoをビルドしてください。
