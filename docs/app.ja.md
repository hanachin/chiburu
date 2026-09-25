[English](app.md) · [README](../README.ja.md)

# Chiburu::App利用ガイド

`Chiburu::App`は、HTTP methodでrouteを宣言できるRack形式のアプリです。
URLの照合とリクエストパラメーターの解析はJavaScriptのHostが行い、
応答を作る処理はRubyのハンドラーに書きます。

## 最初のアプリ

次を`app.rb`へ保存します。ビルド環境の用意は[開発手順](development.ja.md)を参照してください。

```ruby
class App < Chiburu::App
  get "/hello/:name" do
    render "Hello, #{request.params["name"]}!\n",
      content_type: "text/plain; charset=utf-8"
  end
end

Chiburu.run(App.new)
```

```sh
rake build
rake dev
curl http://127.0.0.1:3000/hello/Ada
```

応答は200、本文は`Hello, Ada!`と改行です。未定義の`/missing`は404です。
routeを変更したら再ビルドしてください。manifestとRITE/Wasmは同じビルドのものを配備します。

## routeからハンドラーが呼ばれるまで

1. ビルド時にアプリを初期化し、登録したmethodとpatternを`app/routes.json`へ出力します。
   Worker向けには`app/routes.mjs`も生成します。ハンドラー本体はRuby/RITEに残ります。
2. HostがmanifestからURLPatternを生成し、リクエストのmethodとpathnameを照合します。
3. HostがRack envへ一致したpattern、routeの値、統合済みparamsを追加します。
4. Rubyの`call(env)`がハンドラーを選び、アプリのインスタンスを`self`として実行します。
   戻り値のRackレスポンスをHostがHTTP応答にします。

HostはRubyのクラス名やハンドラー本体を知る必要がありません。
NodeとWorkerは同じmanifestとRuby APIを使います。
Host環境にはURLPatternと標準のRequest/Response/FormData APIが必要です。

## routeを書く

`get`、`post`、`put`、`patch`、`delete`、`head`、`options`はクラスメソッドです。
クラス直下で`get "/path" do ... end`のように宣言します。
ブロックは引数なしで、`request`、`render`、自分で定義したインスタンスメソッドを使えます。

patternは**URLPatternのpathname書式**です。RubyのRegexpではありません。

| 宣言例 | 一致するpathname | routeの値 |
| --- | --- | --- |
| `/hello/:name` | `/hello/Ada` | `"name" => "Ada"` |
| `/files/*` | `/files/a/b.txt` | `"0" => "a/b.txt"` |
| `/about` | `/about` | 空のHash |

URLPatternのグループやワイルドカードの仕様は[URL Pattern API](https://developer.mozilla.org/en-US/docs/Web/API/URL_Pattern_API)を参照してください。
HostはcaptureをURL復号します。例えば`/hello/%E7%8C%AB`のnameは`"猫"`です。
未成立のoptional captureはnilになります。

- 同じmethodのrouteを宣言順に調べ、最初の一致を採用します。`/users/new`を
  `/users/:id`より優先したければ先に宣言します。
- queryは照合条件に含めません。`/hello/Ada?lang=ja`も同じrouteです。
- methodは厳密に区別します。GETの宣言だけではHEADやPOSTに一致しません。
- 同じmethod/patternの重複と不正なURLPatternはビルドエラーです。
- 親アプリからのroute継承と、実行時のroute追加は現在の対応範囲外です。

## request.params

`request`はリクエスト内で遅延生成・キャッシュされます。
現在提供するアクセサーは`request.params`です。これは常に**StringキーのHash**で、
値がなければ`{}`です。`request.body`やRack::Requestの全メソッドは提供していません。

Hostは本文→query→routeの順に浅く統合します。同名キーは**route > query > 本文**です。
例えば、POST `/users/42?id=query&name=query`、JSON本文が
`{"id":"body","name":"body"}`なら、`/users/:id`でのparamsは
`{"id"=>"42", "name"=>"query"}`です。入れ子のHashを再帰的にマージする動作ではありません。

| 入力 | paramsへの取り込み |
| --- | --- |
| query、URL-encodedフォーム | String値。`user[name]`は入れ子、`tags[]`はArray |
| multipart FormData | 文字列フィールドを同じフォーム規則で統合 |
| JSON、`application/*+json` | JSONのHash・Array・数値・真偽値・nilなど |
| トップレベルがHash以外のJSON | `"_json"`キーの値として格納 |
| その他のContent-Type | 本文からのパラメーターは追加しない |

単純なフォームキーの重複は後勝ちです。配列には`tags[]`を使います。
ファイルは試験範囲外で、現実装ではファイル部分を含む要求に415を返します。
`items[][name]`のような配列内オブジェクト、不正なJSONやフォームの型衝突は400です。
Rack応答本文は合計8MiBまでです。VM側の上限は[メモリ設計](memory.ja.md)を参照してください。

解析対象の本文はmultipartの境界等を含め1MiBまで（超過は413）、
フォーム/queryは1024項目・16階層までです。[VMの容量制限](vm-configuration.ja.md)も別途適用されます。

paramsを使わないハンドラーでもHostは解析してenvへ渡します。
Ruby側でパーサーやマージ処理を持つ必要はありません。
値の型は入力によって変わるため、必要な型を確認してから使います。

```ruby
class App < Chiburu::App
  post "/hello" do
    name = request.params["name"]
    if name.is_a?(String)
      render "Hello, #{name}!", content_type: "text/plain; charset=utf-8"
    else
      render "name must be a String", status: 400,
        content_type: "text/plain; charset=utf-8"
    end
  end
end

Chiburu.run(App.new)
```

## renderとRackレスポンス

```ruby
render(body, status: 200, content_type: "text/html; charset=utf-8", headers: {})
```

bodyはStringです。`render`は`[status, headers, [body]]`形式の配列を返します。
処理を終了するメソッドではないので、ハンドラーの最後の式として使います。
暗黙のテンプレート描画や二重render検出はありません。HTMLのエスケープもしないため、
このガイドでは入力をそのまま表示する例に`text/plain`を指定しています。
headersは小文字のヘッダー名を使い、明示した`"content-type"`はcontent_type引数より優先します。

直接`[204, {}, []]`などのRackレスポンスを返すこともできます。
応答形式の詳細は[API](api.ja.md)を参照してください。

## envと404

| envキー | 内容 |
| --- | --- |
| `chiburu.params` | 毎回渡す統合済みHash |
| `chiburu.route_params` | 一致したrouteのcaptureのみ |
| `chiburu.route_pattern` | 宣言時のpattern文字列 |

不一致時は後者2つを省略し、デフォルトの`Chiburu::App#call`が
`[404, {"content-type" => "text/plain"}, ["Not Found"]]`を返します。
Hostが404を決めるわけではありません。`call(env)`を上書きすれば応答を変更できますが、
現在の静的route用focus最適化の対象外になります。
RackのHTTP methodキーは`REQUEST_METHOD`です。

## ビルドとfocus

初期化はビルドRubyとmrubyの両方で動く必要があります。登録内容は決定的にし、
時刻・乱数・リクエスト情報で変えないでください。外部ファイルを読む場合はRakeの依存関係にも追加します。

明示的なfocus境界より前にアプリを生成します。Route handlerとclosure環境は
snapshotへ保存されます。

```ruby
app = App.new
Chiburu.focus
Chiburu.run(app)
```

```sh
CHIBURU_FOCUS=required rake build # 最適化できなければエラー
CHIBURU_FOCUS=off rake build      # 通常のDSL実行
```

autoでは未対応の最適化を通常実行へ戻します。適用結果は`results/build.json`の
`focus_build`に記録します。詳細は[Focus](focus.ja.md)を参照してください。
