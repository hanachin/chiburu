[English](ruby-compatibility.md)

# Ruby の対応範囲

Chiburu では、Array、Hash、String、ブロック、例外など、mruby 4.1.1 の基本機能を使えます。Gem や標準ライブラリを使う場合は、アプリをビルドして必要な動作を確認してください。

Rack アプリケーションの初期化時に、Ruby::Box ごとに空の `ARGV` を用意します。`$*` も同じ配列を参照します。アプリケーションが配列を読み書きしても、ビルドに使ったコマンドの引数には影響しません。

初期化時には `eval`、`Binding#eval`、`class_eval`、`module_eval` でメソッドや定数を定義できます。リクエスト中の Wasm では、ビルド時に保存したメソッド、`Proc`、ラムダを呼び出せます。static AOT では、`class_eval` と `module_eval` に渡す文字列が解析時に確定し、インスタンスメソッドの定義だけを含む場合もコンパイルできます。リクエスト入力を Ruby としてコンパイルしたり、読み込んだ C 拡張をそのまま実行したりすることはできません。[初期化時にメソッドを生成する例と制約](mruby.ja.md#初期化時にメソッドを生成する)

初期化時に定義したメソッドの中で、`defined?(foo)` は `self` の非公開メソッドも検出します。同じ非公開メソッドを `defined?(self.foo)` で調べると `nil` が返ります。どちらも `foo` 自体は呼び出しません。メソッドが見つからず、応答の有無が動的なフックに依存する場合は、コンパイルできないことがあります。

参照するファイルとローカル変数名が既知なら、[コード生成を部分評価](mruby.ja.md#コード生成の部分評価)できる場合があります。実際の値は Wasm で生成済みメソッドに渡します。

リクエスト中の GC 操作、C API、外部コマンドを実行するバッククオートには制約があります。

## mruby 4.1 と Chiburu の対応範囲

[ビルド](mruby.ja.md) で使うのは mruby 4.1.1 の Prism 版 `mrbc` です。初期化は CRuby の `Ruby::Box` 内で行い、リクエスト中に使う機能は Chiburu が解析して Wasm に変換します。コンパイラが構文を受理しても、実行時の値や呼び出し先を解析できないプログラムはビルドできません。

| 項目 | 確認できる動作 |
|---|---|
| 構文 | `"#$global #@ivar #@@cvar"` の展開、文字列と配列の残余パターン、番号付き引数、値付き `break` |
| ハッシュパターン | リクエスト処理での `in {title:, body:}` は、`deconstruct_keys` が返すハッシュの `key?` と `[]` を呼びます。キーはシンボルです。文字列キーにもマッチするかはハッシュ側の実装で決まります。 |
| メソッド | `protected` は呼び出し元の `self` を確認します。非公開の `method_missing`、`Kernel.Integer` などの変換、条件式の `nil?` に対応します。 |
| 比較 | 再帰するコンテナの比較では、比較中の同じ組に戻っても残りの要素を調べます。大きな整数は整数のまま比較、ソートします。 |
| 配列 | `intersection` は引数がなければ重複を保ってコピーし、引数があれば全配列の共通要素を返します。凍結した配列の `reverse!` は要素数にかかわらず `FrozenError` を送出します。 |
| レコード | `Data#with` は指定したメンバーだけを変更した凍結済みのコピーを返します。引数がなければ元のオブジェクトを返します。 |
| シンボル | `Symbol#[]` と `slice` は名前を切り出して文字列を返します。`=~`、`match`、`match?` もシンボル名に適用されます。`nil =~ pattern` は `nil` を返します。 |
| パス | `File.join` はファイルシステムにアクセスせず、入れ子の配列も含めてパスの各要素を `/` で結合します。`File.join(["/blog/", "/posts"])` は `"/blog/posts"` を返します。NUL バイトや再帰的な配列を渡すと `ArgumentError` になります。 |
| 文字列 | UTF-8 の過長表現、サロゲート、U+10FFFF を超える値を不正とします。`scrub` は不正な部分を置換します。例えば `"\xe3\x81".scrub('?')` は `"?"`、`"\xc0\xaf".scrub('?')` は `"??"` です。バイナリ文字列では元のバイト列を保ちます。 |

実行時に受け取る文字列に対して、`lines` とブロック付きの `lines`、`each_line` は、ビルド時に確定する区切り文字列と `chomp:` を扱えます。既定では LF と CRLF を行末に残し、`chomp: true` で取り除きます。空文字列を区切りにすると段落単位に分割します。Wasm はブロックを呼ぶ前に全行を作るため、途中で `break` しても入力全体を分割するコストがかかります。

解析時に確定するエンコーディング名を `text.encode("UTF-8")` のように渡すと、対応する Encoding オブジェクトを渡したときと同じ変換を行います。UTF-8 同士でも独立したコピーを返します。妥当な UTF-8 文字列に対して、`gsub` と `gsub!` は空文字を含まない有限個の ASCII 文字列にマッチするパターンと、固定の ASCII 置換文字列を扱えます。例えば `copy.gsub!(/\r\n?/, "\n")` はマルチバイト文字を分断せずに CRLF と単独の CR を LF に変換します。

初期化時に作った Range は、両端の値と終端を含むかどうかを保持します。`(1...rows.length).find { |i| rows[i].strip == "---" }` のように配列の添字を検索する場合、開始位置が既知の非負整数で、ブロックが外部の状態を変更せず例外も送出しないと証明できるときは、Wasm のループで最初の一致まで調べます。同じ配列のままなら、一致した添字の次から末尾までを切り出せます。

初期化後の `require` は、ファイル名が解析時に確定し、ロードパス上の解決先が初期化時に読み込んだ Ruby ファイルであれば `false` を返します。`require_relative` で先に読み込んだ場合も同様です。Wasm から実行環境のファイルを読み込む機能はありません。

`String#succ` と `next` は Unicode の英数字を繰り上げます。`"a-z".succ` は `"b-a"`、`"９".succ` は `"１０"` になります。`"\xff\xff".b.succ.bytes` は `[1, 0, 0]` です。`scrub` のブロック形式は、不正なバイト列を解析時に切り出せる場合に使えます。詳しくは[文字列のアーキテクチャ](strings.ja.md)を参照してください。

Prism では `f(value, &nil)` のようにブロックを渡さずに呼び出せます。mruby 4.0 で使えた `def f(value, &nil)` という仮引数の宣言は構文エラーです。ブロックを拒否する場合は `&block` で受けて明示的に検査してください。

Chiburu は Ractor をサポートしないため、`shareable_constant_value` マジックコメントを無視します。定数の値を凍結する必要がある場合は、明示的に `freeze` してください。

正規表現には CRuby の挙動を基準とした Chiburu の `Regexp` と `MatchData` を使います。`mrbc` が `$1` や `$&` を `$~` へのメソッド呼び出しに展開した場合も、Chiburu が管理するマッチ結果を参照します。mruby の正規表現エンジンやその全機能を Wasm に組み込むことはありません。

`Regexp.escape` と `Regexp.quote` は実行時の文字列をエスケープできます。`Regexp.new` と `Regexp.compile` はオプションが確定していれば、照合しない場合も生成時に動的なパターンを検査します。`regexp.mjs` が出力された場合は `app.mjs` と同じ場所に配置してください。`Regexp.compile(pattern).match?(text)` がコンパイルできる場合も、名前付きキャプチャの一覧など、解析時に確定しない情報の取得には制約があります。

開発用 mruby で利用できる拡張と Edge で利用できる API は異なります。`mruby-env`、`mruby-process`、`mruby-signal` をビルドマシンの環境変数、プロセス、シグナルに接続するリクエスト用 API はありません。`IO.pipe`、`Task::Queue`、任意拡張の `mruby-string-bitops` も対象外です。ゲストの `RUBY_VERSION` は CRuby 互換の値で、`mrbc` の版を示すものではありません。

`nix develop .#validation -c rake check:native_rite check:mruby41` で初期化とリクエスト時の動作を確認できます。リクエストのテストでは生成した Wasm の Rack 応答を mruby 4.1.1 と CRuby で照合し、正規表現の期待値には CRuby を使います。

## オブジェクトの寿命と GC

静的 AOT では、[RubyState ごとに初期化イメージのオブジェクトの寿命を保証します](architecture.ja.md#rubystate-とオブジェクトの寿命)。同じ Wasm インスタンスを共有する別のリクエストに変更は引き継がれません。

| 操作 | 挙動 |
|---|---|
| `ObjectSpace::WeakMap#[]` | 初期化時に保存した組について、キーの同一性を解析で証明できる場合に値を返します。同じ内容の別の文字列では一致しません。リクエスト中の未登録キーの参照、追加、更新、削除はコンパイルを拒否します。 |
| `GC.start` | `nil` を返します。WeakMap の組は消えません。 |
| `ObjectSpace.define_finalizer(obj, callable)` またはブロック付きの呼び出し | 凍結した `[0, callable]` を返します。コールバックを実行するキューは持たず、プログラム終了時にも呼び出しません。 |
| `ObjectSpace.undefine_finalizer(obj)` | 対象のオブジェクトを返します。 |

回収や終了時のコールバックに依存する処理は CRuby と結果が異なります。必要な後処理には `ensure` を使ってください。

## リクエスト中の文字列処理

静的 AOT では、Ruby の文字列操作と同じ結果を得られる場合に、JavaScript の組み込み関数やホスト側の処理を使います。たとえば `strip`、`lstrip`、`rstrip` とその破壊的メソッドは、[JS 文字列への参照](strings.ja.md)があれば、文字列全体を Wasm にコピーせずに両端の空白を取り除けます。エンコーディングの保持、凍結の確認、元のオブジェクトへの変更は Wasm が担います。不正な UTF-8 など、JS 文字列への参照がない入力は元のバイト列で処理します。

両端で空白として扱うのは ASCII のスペースと `\t` から `\r` までです。末尾では NUL も取り除きます。全角空白や BOM は残ります。UTF-8 の `strip` と `rstrip` は、切り出す範囲のバイト数を文字数として使うため、マルチバイト文字の後に空白が残ることがあります。破壊的メソッドはバイト位置で切り詰めます。

| UTF-8 の入力 `s` | 操作 | Chiburu | CRuby 4.0.10 |
|---|---|---|---|
| `"\0a\0"` | `s.strip` | `"\0a"` | `"a"` |
| `"é" + " " * 3` | `s.rstrip` | `"é "` | `"é"` |
| `"é" + " " * 3` | `s.dup.strip!` | `"é"` | `"é"` |

[互換性テスト](../validation/js-strings/check.mjs)では、同じ入力を JS 文字列とバイト列の両方で渡し、結果を照合します。

静的 AOT では、解析中にパターンとオプションを確定できれば、式展開を含む正規表現をコンパイルできます。たとえば `LOWER = /[a-z]+/` を埋め込んだ `/\A#{LOWER}\.test\z/i` は `a.TEST` にマッチし、`A.test` にはマッチしません。埋め込んだ正規表現は大文字と小文字を区別する設定を保ちます。リクエストから受け取るパターンは事前にコンパイルできません。

### HTML のエスケープ

Ruby 4 の標準ライブラリの `erb/util.rb` と `cgi/escape.rb` は、オプションの C 拡張がない環境でも動く Ruby 実装を同梱しています。Chiburu はこの2か所の読み込みで `LoadError` を発生させ、ライブラリ自身の Ruby 実装をコンパイルします。アプリが直接行う `require` や、同名のプロジェクト内のファイルにはこの選択を適用しません。

`rake check:erb_views` は `ERB::Util.html_escape`、`ERB::Util.h`、`CGI.escapeHTML`、`Rack::Utils.escape_html` の出力を CRuby と照合します。ERB の `<%= ... %>` は自動的にエスケープしません。[ブログの例](../examples/sinatra-blog/README.ja.md#erbビュー)では HTML に値を埋め込む処理と、URL のパスに使える値の検査を分けています。

## リクエスト中の時計

`Process.clock_gettime(Process::CLOCK_MONOTONIC)` はホストの `performance.now()`、
`Process::CLOCK_REALTIME` は `Date.now()` を読みます。呼ぶたびに実行時に読み、
応答本文を閉じるブロックにも開始時刻を渡せます。Worker では I/O を挟まない間に
時計が進まないことがあります。単位を細かくしても時計の分解能は上がりません。

- 単位の既定は `:float_second` です。`:float_millisecond`、`:float_microsecond`、
  `:second`、`:millisecond`、`:microsecond` にも対応します。`:nanosecond` は
  実行時の整数の範囲に収まる単調時計で使えます。時計と単位は解析時に確定している必要があります。
- 浮動小数点の時刻は binary64 のまま保持します。時刻同士や数値リテラルとの四則演算、
  大小比較、整数変換、固定小数点の書式指定（例 `sprintf('%.4f', stop - start)`）に対応します。
- `Process.pid` はログ用の仮想プロセス番号 `1` です。リクエストの識別には使えません。
  リクエストごとに独立した RubyState では、実行中のファイバーが一つのため、
  `Monitor.new.synchronize` はその状態の中でブロックを実行します。

## Rack の環境

`env[key]` と `env.key?(key)` には実行時に決まる文字列も使えます。同じ項目を異なるキー式から参照しても、Ruby の代入や削除はそのリクエスト内で共有されます。`env.clear` の後は元の入力を再取得しません。環境全体を列挙する `env.each` は未対応です。書き込み時にキーの内容を固定できない場合など、解析で同一性を保証できない操作はコンパイル時に拒否します。[HTTP ヘッダーの渡し方](app.ja.md)も参照してください。

`env.fetch(key)` はキーがない場合と、値が `nil` や `false` の場合を区別します。キーがない場合だけブロックにキーを渡します。ブロックがなければ既定値を返し、既定値もなければ `KeyError` を送出します。

静的 AOT では `ENV["リテラル"]` で `capture.environment` に明示した公開設定を読めます。値は凍結済みの文字列で、未指定のキーは `nil` です。設定はビルド時のスナップショットに入ります。Worker のシークレットやプロセスの環境変数は自動では取り込みません。

### Sinatra の Classic 記法

`require 'sinatra'` の後にトップレベルの `get` でルートを定義し、`config.ru` で
`run Sinatra::Application` を指定できます。
[ビルド設定](app.ja.md)の `capture.environment` に次の値を指定してください。

```json
{"APP_ENV": "production", "RACK_ENV": "production"}
```

Sinatra の production 環境の既定設定で動作します。アクセスログは
`Rack::CommonLogger` が応答本文を閉じるときに `rack.errors` に書き込みます。
経過時間には上記の単調時計を使います。

環境変数を省略すると Sinatra は development を選びます。Chiburu は環境や
ホストの許可条件を自動で変更しません。development の既定構成と、ソースコードを
表示する開発用の例外画面はサポート対象外です。

## Web Crypto と OpenSSL

初期化時に `require "chiburu/openssl"` を指定すると、リクエスト処理で [OpenSSL 互換 API](../lib/chiburu/openssl.rb) を使えます。Cookie ストアを使う場合は自動的に読み込みます。RubyState が暗号処理の設定と入力を保持し、[Web Crypto](../runtime/host/crypto.mjs) が暗号化、復号、HMAC を実行します。

- `OpenSSL::Cipher` は AES-128/192/256-GCM、12 バイトの IV、16 バイトの認証タグ、追加認証データに対応します。`update` は入力を蓄えて空のバイナリ文字列を返し、`final` が結果全体を返します。復号時に認証が失敗すると `OpenSSL::Cipher::CipherError` を送出します。逐次出力が必要な用途には使えません。
- `OpenSSL::HMAC.digest` は `"SHA256"` または `OpenSSL::Digest.new("SHA256")` を受け取ります。`OpenSSL.fixed_length_secure_compare` は同じバイト長の値を比較します。
- `SecureRandom.random_bytes` は 1 回に 65,536 バイトまで生成できます。`Base64` は `strict_encode64`、`strict_decode64`、`urlsafe_decode64` に対応します。

## Cookie セッション

[Cookie ストア](../lib/chiburu/rack/session_cookie.rb)は Rack Session 2.1 の `Rack::Session::Encryptor::V2` をコンパイルして使います。メッセージごとの鍵の導出、パディング、Cookie 内部のデータの組み立てと検証は gem の Ruby コードが担います。[初期化](../lib/chiburu/rack/session_data.rb)では JSON を選び、秘密鍵の代わりに [HMAC を計算するための参照](../runtime/host/bound-key.mjs)を渡します。`sessionSecret` は 64 バイト以上とし、V2 が使う先頭 32 バイトをホストで非抽出の鍵として読み込みます。Wasm が受け取るのはメッセージごとの導出鍵です。秘密鍵をソースやビルド設定に書くと成果物に含まれるため、必ず実行時のバインディングを使います。

セッションのシリアライズには引数を 1 つ取る `JSON.dump` と `JSON.load` を使います。それぞれ `JSON.generate` と `JSON.parse` と同じ動作をします。Cookie 名と鍵が同じ場合、`serialize_json: true` の V2 Cookie と相互運用できます。文字列キーと JSON で表せる値を使います。V1、Marshal、独自の coder、鍵のローテーション、`expire_after` には対応していません。Cookie 名、等号、エスケープ後の値の合計は 4096 バイト以内に収めます。

リクエストごとに独立した RubyState を使います。Cookie がない場合や認証に失敗した場合は空のセッションから始めます。`session.destroy` でデータを消去し、次の保存時にセッション ID を更新します。古い有効な Cookie を持つ人は引き続きそれを使えます。即時失効が必要なアプリにはサーバー側の状態管理が必要です。

[Sinatra のセッションと明示的な Rack ストア](app.ja.md#cookie-セッション)はいずれもリクエストごとにセッションの Hash を作ります。ミドルウェアの入口で Cookie を復元し、ルートがセッションに触れない場合も通常は応答ごとに新しい暗号化 Cookie を発行します。

`rake check:rack_sessions` では [gem の Encryptor を直接使うアプリ](../validation/rack-session/encryptor.ru)を含め、CRuby と Wasm で V2 Cookie の相互運用を両方向で検証します。

## Rack のフォーム

Rack 3.2 の標準設定では、URL エンコード形式は[バイト列を扱うデコーダー](../compiler/ruby/host/query-service.mjs)、multipart のテキスト項目は[ホストの FormData](../compiler/ruby/host/multipart-service.mjs) で読み取ります。項目の順序と重複を保ち、入れ子の展開とクエリとの結合は Rack が行います。multipart のファイル項目と不正な UTF-8 はエラーになります。

`Rack::Request#form_pairs` は `rack.input` の現在位置から読みます。URL エンコード形式では、`env["rack.request.form_vars"]` にデコード前の文字列が残ります。Rack が取り除く末尾の NUL は含みません。multipart の解析が成功した場合はこのキーを設定しません。`rewind` するとどちらも元の本文を先頭から読み直せます。

`Rack::Multipart.parse_multipart` は、テキスト項目を正常に読み取ると `env["rack.tempfiles"]` に新しい空配列を設定します。長さがゼロ、または境界文字列がない場合は入力位置を保ち、Rack の `Parser::EMPTY.tmp_files` を設定します。デコーダーがエラーを返した場合は既存の値を保ちます。ホストへの委譲は標準の入力、バッファーサイズ、一時ファイル生成用の処理と `Rack::Multipart::ParamList` の組み合わせが対象です。

multipart の解析に失敗すると、[Ruby アダプター](../compiler/ruby/host/multipart.rb) が読み取り済みのバイト数だけ入力を進めてから例外を送出します。たとえば境界の指定が重複していれば `rescue` で本文を先頭から読めます。本文の途中で終端に達した場合は、その時点までに読んだ部分を飛ばします。

| 失敗の種類 | Ruby で捕捉できる例外 |
|---|---|
| 境界パラメーターが不正、または本文サイズの上限を超過 | `Rack::Multipart::Error`（`BoundaryTooLongError` の別名） |
| 本文が空、または解析途中で入力が終了 | `Rack::Multipart::EmptyContentError`（`EOFError` のサブクラス） |
| 追加の読み取りが必要だが宣言された長さに達する前に入力が終了 | `EOFError`（`bad content body`） |
| 項目数が `Rack::Utils.multipart_total_part_limit` に到達 | `Rack::Multipart::MultipartTotalPartLimitError` |

Rack の初期化時にサイズや項目数の上限を変更する場合は、`CHIBURU_BUILD_OPTIONS` の `capture.environment` に `RACK_MULTIPART_PARSER_BYTESIZE_LIMIT` や `RACK_MULTIPART_TOTAL_PART_LIMIT` を文字列で渡します。シェルの環境変数は自動では引き継がれません。

ファイル項目と不正な UTF-8 は Chiburu の制約で `Rack::Multipart::Error` になります。ほかの不正な本文については、ホストの `FormData` が返す情報だけでは Rack と同じ原因を特定できない場合があります。

[Rack と JS の分担を示す図](architecture.ja.md#rack-フォームの処理)と[本文を転送するタイミング](strings.ja.md#rack-の入力本文)では、同じフォームを例に処理を追えます。

## mruby 4.0.0 での互換性試験の記録

以下は 4.0.0 の試験に限った集計です。4.1 の追加機能は含まれません。

2026年11月26日時点の静的AOTの結果です。mruby 4.0.0の標準コアと25拡張から抽出した1,133件のうち、生成したWasmがmrubyの期待値を満たしたのは1,118件です。Rangeの2件はCRuby 4.0.0で別途確認しました。**CRuby互換性の指標に使う `ruby/spec` は未測定です。**

## 測定した範囲

| テスト群 | 収録ケース | mrubyと一致 | CRubyを採用し一致 | 設計上の対象外 | 参照ビルドで未実行 |
|---|---:|---:|---:|---:|---:|
| 標準コア | 612 | 603 | 1 | 8 | 0 |
| コア拡張25種 | 521 | 515 | 1 | 1 | 4 |
| **合計** | **1,133** | **1,118** | **2** | **9** | **4** |

1件は上流の `assert` ブロック1個です。ブロック内に複数の照合式がある場合も1件と数えます。元のRubyコードを比較用mrubyと生成Wasmで検証し、トップレベルのレシーバーやソース位置が結果に影響するケースは、その文脈を保って判定しました。標準コアの採用判定は604件です。

標準コアには基本構文、ブロック、例外、Array、Hash、String、数値、Range、Enumerable、Class、Module、Procなどを含みます。表の分母は収録したケース数です。表にない拡張、標準ライブラリ全体、実VMとAOTが連携する経路には、この数値を適用できません。

## コア拡張の内訳

| 拡張 | mrubyと一致 / 収録 | 残りの内訳 |
|---|---:|---|
| `mruby-array-ext` | 44 / 44 | 全件一致 |
| `mruby-catch` | 8 / 8 | 全件一致 |
| `mruby-class-ext` | 8 / 8 | 全件一致 |
| `mruby-compar-ext` | 1 / 1 | 全件一致 |
| `mruby-data` | 11 / 11 | 全件一致 |
| `mruby-encoding` | 3 / 3 | 全件一致 |
| `mruby-enum-ext` | 29 / 29 | 全件一致 |
| `mruby-enumerator` | 51 / 52 | GC 1件 |
| `mruby-hash-ext` | 26 / 26 | 全件一致 |
| `mruby-kernel-ext` | 9 / 9 | 全件一致 |
| `mruby-metaprog` | 31 / 31 | 全件一致 |
| `mruby-method` | 30 / 30 | 全件一致 |
| `mruby-numeric-ext` | 13 / 13 | 全件一致 |
| `mruby-object-ext` | 8 / 9 | Cテスト補助 1件 |
| `mruby-pack` | 16 / 16 | 全件一致 |
| `mruby-proc-ext` | 10 / 12 | Cテスト補助 2件 |
| `mruby-range-ext` | 8 / 9 | CRubyと一致 1件 |
| `mruby-set` | 40 / 40 | 全件一致 |
| `mruby-sprintf` | 8 / 8 | 全件一致 |
| `mruby-strftime` | 17 / 17 | 全件一致 |
| `mruby-string-ext` | 65 / 65 | 全件一致 |
| `mruby-struct` | 28 / 28 | 全件一致 |
| `mruby-symbol-ext` | 7 / 8 | 参照側の任意機能 1件 |
| `mruby-time` | 43 / 43 | 全件一致 |
| `mruby-toplevel-ext` | 1 / 1 | 全件一致 |

## 別判定・対象外・未実行の理由

IDは第4回検証記録のケース番号です。

| テスト群・ID | 対象 | 判定と理由 |
|---|---|---|
| 標準 #461 | `Range#last` | CRuby準拠。`(1..10).last` は `10`、`(1..).last` は `RangeError`。mrubyのテストは後者に `nil` を期待する。 |
| 拡張 #949 | `Range#cover?` | CRuby準拠。引数にRangeを含む19式すべてがCRubyと一致し、うち3式がmrubyと異なる。例として `("a".."c").cover?("b".."d")` はWasmとCRubyで `false`。 |
| 標準 #222、#253〜257、拡張 #1048 | rescue中のGC、GC制御、EnumeratorとGC | 対象外の7件。リクエスト中の実際の回収や GC の調整を前提とする試験は対象外。 |
| 標準 #160 | 呼び出し時のレジスタ割り当て | 対象外。mruby VMのレジスタ窓に関する回帰試験で、AOTは処理をWasm命令に変換する。 |
| 標準 #611 | `mrb_vformat` | 対象外。比較用mrubyに `TestVFormat` を組み込んで参照側は実行済み。試験の対象はmrubyのC API。 |
| 拡張 #818 | C経由の `instance_exec` の引数転送 | 未実行。比較用mrubyに試験用関数 `instance_exec_from_c` がない。Rubyからの呼び出しは別ケースで検証する。 |
| 拡張 #845、#846 | `mrb_proc_new_cfunc_with_env`、`mrb_cfunc_env_get` | 未実行。比較用mrubyにCテスト用クラス `ProcExtTest` がない。 |
| 拡張 #958 | `Symbol.all_symbols` | 未実行。比較用mrubyで `MRB_USE_ALL_SYMBOLS` が無効のため、上流テストの実行条件を満たさない。 |

## アプリで結果を使うとき

- **入力が実行時に決まる場合。** 今回の `String#succ` と浮動小数点書式化の追加対応は、値が解析時に確定する場合を扱う。`String#dump` とトリムは、NULや不正なUTF-8を含む実行時入力でも別途照合した。
- **既存クラスを変更する場合。** AOTが扱う変更はコンパイル時に確定できる範囲。たとえば `Integer#to_s` は、別名の作成、削除、復元と、変更前に取得したMethodの呼び出しを確認した。
- **CRubyと結果が異なる場合。** `"る".dump` は現在のWasmとmrubyで `"\xe3\x82\x8b"`、CRuby 4.0.0で `"\u308B"`。今後は対象CRubyと `ruby/spec` で合否を判定し、意図したmrubyとの差をケースごとに記録する。

## 測定記録と更新方法

第4回検証記録の `evidence/mruby-4.0.0/official-core-after.json` と `evidence/mruby-4.0.0/combined-extensions-after.json` には、ケースID、上流ファイル・行番号、参照側とAOT側の結果がある。`evidence/mruby-4.0.0/range-last-cruby.json` と `evidence/mruby-4.0.0/range-cover-cruby.json` にRangeの別照合を収録した。更新時は同じIDを一度ずつ集計し、期待値が異なるケースには採用した処理系と理由を残す。


公開版はRust VMでRITEを実行し、公開版の対象ケースを集計している。版ごとの件数を比較するときは、実行方式と対象ケースを確認する。[hanachin/chiburuのRuby対応範囲](https://github.com/hanachin/chiburu/blob/7a42405a191e164747a5310eaa7d28652dda73dd/docs/whole-coverage.ja.md)

## strscan の静的AOT対応

`require 'strscan'` の後、リクエスト中に作った `StringScanner` は、元の文字列への参照、バイト位置、キャプチャ範囲をWasm内に保持する。`scan` と `skip` は成功時に位置を進め、`check` と `match?` は位置を保つ。いずれも直前の照合結果を更新する。`scan_until`、`[]` による番号付きキャプチャ、`pos`、`pos=`、`peek`、`getch`、`get_byte`、`reset`、`string=` にも対応する。サブクラスの `initialize` が `super(text)` を呼ぶ場合も同じスキャナーを使い、Ruby のインスタンス変数を保持します。

文字列パターンはバイト列を照合する。正規表現リテラルのうち、文字クラス、先頭バイトで選べる選択肢と反復、最大8組の番号付きキャプチャで表現できるものは Wasm 内の表で照合します。アトミックグループなど表に収まらない式は、ホストの正規表現実装が扱えるテキストに限り、照合結果のバイト範囲を Wasm に戻します。既定では現在位置から後ろの部分を照合対象とし、`fixed_anchor: true` では原文の先頭を基準にします。キャプチャは番号で取得します。非ASCIIバイトや英字の大小を区別しないバイト照合では、入力がバイナリかASCIIだけであることをコンパイラが確認する。
