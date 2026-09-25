[English](usage.md)

# 利用ガイド

Chiburuは、用途に合わせてRuby VMを小さくする実行環境です。Cloudflare Workers向けのWebアプリと、Linux向けの単体CLIを作れます。

## 向いているアプリ

- 小さなWeb APIとHTTP endpoint
- 静的なrouteと設定を持つWorker
- 短時間で完了する変換、検証、応答処理
- 標準入出力で完結するCLI
- メモリ上限をビルド時に決められる処理

Chiburuは、Ruby全体を常駐させるのではなく、アプリが使う部分を残すことを重視します。

## リクエストの流れ

1. Cloudflare Workerが`Request`を受け取ります。
2. HostがRack envを作ります。
3. Workerは新しいWasm VMを作ります。
4. VMは`Host.read("rack://env")`でenvを受け取ります。
5. Rubyの`app.call(env)`を実行します。
6. Rack responseをHostへ渡します。
7. Hostが`Response`を返します。
8. VMはそのリクエストと一緒に破棄されます。

Worker isolateやコンパイル済み`WebAssembly.Module`は再利用できます。Ruby VMの可変状態はリクエストごとに分離されます。

## Rackの入口

アプリは次の形です。

```ruby
class App
  def call(env)
    [200, {"content-type" => "text/plain"}, ["hello\n"]]
  end
end

app = App.new
Chiburu.focus
Chiburu.run(app)
```

`env`にはHTTPメソッド、path、query、server情報、scheme、request headerが入ります。
responseは`[status, headers, body]`です。

永続状態や外部サービスはHost側に置きます。Ruby VMは要求ごとの処理に集中します。

## focusを使う

初期化が終わる位置に`Chiburu.focus`を置きます。

```ruby
routes = build_routes
config = load_config

Chiburu.focus

Chiburu.run(App.new(routes, config))
```

ビルドはfocusより前の状態を使って、後半で必要なメソッド、IREP、ランタイム機能を選び直します。
詳しくは[Focus](focus.ja.md)を参照してください。

## メモリ

VMはGCを持ちません。代わりに、文字列、Array、Hash、frame、stackなどの上限をビルド時に決めます。
小さい上限は小さいVMを作りやすくします。アプリが必要とする量に合わせて設定してください。

設定値は[VM設定](vm-configuration.ja.md)を参照してください。

## 現在の公開範囲

- `Chiburu::App`の静的routeとRack形式のHTTP入出力
- JSON、Regexp、TimeのHost連携
- UTF-8中心のString処理
- mruby 4.0を基準にしたRubyコアの選択実装
- ビルド時の機能選択
- focusによる2フェーズ特殊化
- Cloudflare Workers用HostとLinux CLI

Ruby互換性の詳細は[対応範囲](whole-coverage.ja.md)を参照してください。
