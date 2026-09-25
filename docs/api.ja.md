[English](api.md)

# API

Chiburuの公開入口は小さく保ちます。RubyアプリはRack形式で動き、Host資源は`Host.read` / `Host.write`で接続します。

## Chiburu.focus

```ruby
Chiburu.focus
```

アプリケーション初期化の終点を示します。引数はありません。通常実行では`nil`を返します。
ビルドはこの境界を使って後半のRubyを特殊化します。

## Chiburu.run

```ruby
Chiburu.run(app)
```

`app.call(env)`を実行し、その戻り値をRack responseとしてHostへ渡します。

`call`の戻り値:

```ruby
[status, headers, body]
```

- `status`: 200..599のInteger
- `headers`: 小文字のHTTP header名を持つHash
- `body`: Stringを列挙するオブジェクト

Array bodyはresponse全体を1回でHostへ渡します。その他のbodyは`each`で順に書き込みます。`close`があれば実行後に呼びます。

## Rack env

現在のenvには次を入れます。

- `REQUEST_METHOD`
- `SCRIPT_NAME`
- `PATH_INFO`
- `QUERY_STRING`
- `SERVER_NAME`
- `SERVER_PORT`
- `SERVER_PROTOCOL`
- `rack.url_scheme`
- `CONTENT_TYPE`
- `CONTENT_LENGTH`
- `HTTP_*`

`CONTENT_TYPE`と`CONTENT_LENGTH`は`HTTP_`を付けません。

## Rack response

Hostは次を検証して`Response`を作ります。

- statusは200..599
- header名は小文字
- body chunkはString
- 204と304はbodyを持たない
- `Content-Length`があればbody長と一致する
- response body合計は8MiBまで
- HEADではbodyを返さない

## Host resources

VM primitive:

```ruby
Host.read(resource)
Host.write(resource, value)
Host.delete(resource, value)
```

旧名の`Cloud`は登録しません。実行環境を限定しないAPI名として`Host`を使います。

現在のRack runtimeが使う資源:

| Resource | Direction | Value |
|---|---|---|
| `rack://env` | read | Rack env Hash |
| `rack://response` | write | `[status, headers, body]` |
| `rack://response/status` | write | status |
| `rack://response/headers` | write | headers |
| `rack://response/body` | write | body chunk |

複合値はJSON文字列にせず、型付きのHost frameで1回のHost callとして渡します。

## Rubyの範囲

Chiburuはmruby 4.0を比較基準に、アプリで必要なRuby機能を選択して組み込みます。
詳細なクラス・メソッドの測定結果は[対応範囲](whole-coverage.ja.md)を参照してください。
