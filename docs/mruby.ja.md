[English](mruby.md)

# Chiburu が mruby を使うところ

Chiburu は mruby 4.1.1 のコンパイラ `mrbc` で Ruby ソースをバイトコードに変換します。ビルド時には、リンクした命令列から Ruby を生成し、CRuby の `Ruby::Box` 内でアプリを初期化します。Rust のコンパイラは、その初期化で得た状態からリクエスト処理を解析します。[アーキテクチャ](architecture.ja.md)

開発用の Nix シェルは Prism を同梱した [mruby 4.1.1 の公式配布物](https://github.com/mruby/mruby/releases/tag/4.1.1) から `mrbc` と `mruby` をビルドします。`nix develop .#validation` では、UTF-8 と `mruby-encoding` を有効にした比較用の `MRUBY_REFERENCE` も使えます。

どちらのビルドにも [mruby のハッシュパターンの修正](https://github.com/mruby/mruby/commit/0e6bac0e5a7eeb3acda7c189da1dde871e1d1109) を適用しています。`in {title: String => title}` で `String === 値` の順に照合するためです。Nix を使わない場合は、4.1.1 に[同じパッチ](../toolchain/mruby-hash-pattern.patch)を適用してビルドした `mrbc` を `MRBC` に指定します。

`mrbc --version` で `RITE0400` と `Parser: Prism-…` を確認できます。4.0 と 4.1 では RITE の形式が同じでも生成する命令列が異なります。ビルドは `mrbc` の実行ファイルの SHA-256 も記録し、コンパイラを差し替えたときに古いバイトコードが再利用されるのを防ぎます。

## Gemfile とアプリを一つのビルドにまとめる

```mermaid
flowchart TD
    Gemfile["Gemfile・Gemfile.lock"]
    App["config.ru・アプリの Ruby ソース"]
    Bundler["Bundler で Gem を解決"]
    Loader["読み込み先を調べる"]
    Prep["Ruby ソースを前処理"]
    Mrbc["mrbc でファイルごとに変換"]
    Bundle["RITE バイトコードと読み込み先の対応表"]
    Init["Ruby ファイルを生成して初期化"]
    Prepared["prepared.json"]
    Rust["Rust でリクエスト処理を解析・Wasm を生成"]

    Gemfile --> Bundler -->|"Gem のソースを探すパス"| Loader
    App --> Loader
    Loader -->|"アプリと依存先の Ruby ソース"| Prep
    Prep --> Mrbc --> Bundle
    Bundle --> Init --> Prepared --> Rust
```

Bundler はビルド側で使う Gem とその読み込みパスを解決します。Chiburu は、その情報とアプリのソースを使い、`require` や `require_relative` で参照されるファイルを調べます。図は処理の依存関係を示しています。Rake はローダーが依存先をたどる前に `config.ru` を Rack アプリの登録コードで包みます。

`mrbc` は Ruby のファイルを一つずつ、RITE 形式に変換します。Chiburu はバイトコードをまとめ、各ファイルのパスと先頭の命令列を対応付けます。初期化中に `require` が呼ばれると、その表から実行するファイル本体を選び、読み込み済みかどうかを記録します。Gemfile にある Gem を利用できるかは、アプリが使う Ruby の機能やライブラリに依存します。

## 変換例

### config.ru を Rack アプリの登録に変える

利用者は普段どおり `config.ru` に書きます。

```ruby
require_relative "app"
run App.new
```

Chiburu がコンパイル前に作る Ruby ソースは、読みやすく整形すると次の形です。

```ruby
::Chiburu.run(::Rack::Builder.new do
  require_relative "app"
  run App.new
end.to_app)
```

初期化時に Rack の DSL が実行され、`to_app` が作ったアプリをリクエスト処理の入口として登録します。ミドルウェアがあれば、このときに組み立てます。`require_relative` は元の `config.ru` の位置を基準に解決します。

### Ruby のメソッドを命令列に変える

```ruby
def greet(name)
  "Hello, " + name
end
```

`mrbc --no-optimize -v -o greet.mrb greet.rb` で出力したメソッド本体から、主な命令を抜粋します。

```text
STRING  R3  L[0]
MOVE    R4  R1
SEND    R3  :+  n=1
RETURN  R3
```

文字列リテラルを置き、引数 `name` を移し、`+` を呼び、結果を返します。ソースの構文を命令にする規則は mruby に任せられます。Chiburu は `SEND` がどのメソッドを呼ぶか、初期化で分かる受信者や実行時の値に応じて扱います。

## 初期化時にメソッドを生成する

次の例では、ビルド時に `class_eval` が `message` を定義します。`prefix` は初期化時に決まりますが、`name` にはリクエストから得た値を渡せます。

```ruby
class Greeting
  prefix = "Hello"
  class_eval('define_method(:message) { |name| "#{prefix}, #{name}!" }')
end
```

生成した Ruby は、`eval` の呼び出し元のローカル変数と CRuby の `Binding` の間で値を読み書きします。Chiburu は文字列から定義されたメソッドの本体を取り出して `mrbc` でコンパイルし、参照する変数と一緒に IR に組み込みます。複数のメソッドが同じ変数を参照する場合、同じリクエスト内で変更を共有できます。

初期化中に作成した `Proc` やラムダも保存できます。たとえば次の `label0` と `label1` は、それぞれの反復で受け取った `n` を保持します。`prefix` は外側の同じ変数を参照するので、初期化の最後に代入した値が両方に反映されます。

```ruby
class Labels
  prefix = "item"
  class_eval('2.times { |n| define_method("label#{n}") { prefix + n.to_s } }')
  prefix = "row"
end

Labels.new.label0 # => "row0"
Labels.new.label1 # => "row1"
```

同じ変数を捕捉したクロージャは、リクエスト内でその変数への書き込みを共有します。

生成した定義を `remove_method` で消しても、取得済みの `UnboundMethod` にはメソッド本体が残ります。Chiburu はこの本体と定数の探索範囲を記録します。初期化中に文字列パスで `File.read` や `File.binread` を呼ぶと、そのファイルも再ビルドの対象に加わります。

## コード生成の部分評価

[ブログ](../examples/sinatra-blog/app.rb)の `erb :post, locals: {title: post["title"], post: post}` では、記事を取得する前にファイル名、スコープのクラス、キーが分かります。Sinatra がファイルを探し、Tilt が Ruby コードを生成します。アプリ側でこれらの情報を別途宣言する必要はありません。

1. [解析器](../src/staged_call.rs)は、レシーバー自身のファイルを参照するメソッドがオブジェクトを返し、その直後に一度だけ使われる箇所を探します。次の呼び出しの引数は `self`、キーが分かるハッシュ、任意のブロックです。間にレジスターのコピーがあっても、中間オブジェクトへの参照が後に残らなければ扱えます。
2. [ビルド処理](../compiler/ruby/capture/staged_call.rb)は初期化済みの Ruby::Box を含むプロセスを `fork` します。確定した引数とリクエスト側のハッシュのキーだけを渡します。[記録処理](../compiler/ruby/capture/staged_runtime.rb)は、生成した `UnboundMethod#bind_call` にスコープ、ハッシュ、ブロックがそのまま渡るところで本体の実行を止めます。ファイル依存を記録し、レシーバーから読んだ値を照合し、対応するフィールドへの書き込みとハッシュのキー削除を解析側に伝えます。ここで書き込むメモ化テーブルは、リクエスト側から観測されないことが条件です。
3. `mrbc` でメソッドと配下のブロックをコンパイルします。解析器は定数の探索範囲とともに取り込み、解析パスをまたいで再利用します。実際のハッシュとブロックを受け取り、ヘルパー呼び出し、`yield`、`ensure` を実行するのは Wasm です。

[`run Blog`](../examples/sinatra-blog/config.ru) では、Sinatra が初回の呼び出しでミドルウェアとプロトタイプを組み立てます。`erb` のレシーバーはリクエストごとに作られる複製です。初期化時に保存したレシーバーは参照で特定します。リクエスト中に作るレシーバーについては、解析器がクラスを伝え、生成処理がフィールドを読むたびに値を返します。ビルド処理はコンストラクターを呼ばずにオブジェクトを確保し、同じオブジェクトへの複数の参照や循環参照を保ってフィールドを接続します。空の通常のハッシュは生成専用のキャッシュとして使えます。生成後にリクエスト側のコードがそのハッシュを参照・変更する場合は対象外です。

[生成処理の子プロセス](../compiler/ruby/capture/staged_call.rb)では、`Encoding.default_external` を UTF-8、`Encoding.default_internal` を `nil` に設定します。指定のない `File.read` は UTF-8 として読み、`File.binread` は ASCII-8BIT のままです。親プロセスの設定は変わりません。生成したメソッドが返す文字列のエンコーディングは、[実行時に連結する値も含めて解析します](strings.ja.md)。

信頼できるソースツリーと `fork` 対応のビルド環境で、アプリを指定してビルドしてください。準備済みのスナップショット単体には実行可能な Box は含まれません。プロセスの複製は Ruby の状態を分離しますが、セキュリティ上のサンドボックスにはなりません。ファイルがアプリのディレクトリ内にあり、生成処理に必要な値がリクエストを受ける前に確定できる場合が対象です。任意の入出力やリクエスト時の汎用的な Ruby 評価は対象外です。

## リクエスト中にメソッドを定義する

static AOT では、次のように解析時に確定する文字列を `class_eval` や `module_eval` に渡せます。

```ruby
template = Class.new
template.class_eval("def title(text); yield(text); end")
template.new.title(env["QUERY_STRING"]) { |text| "[" + text + "]" }
```

解析器は [生成コードのコンパイラ](../compiler/ruby/capture/generated_source.rb)で構文を検査し、`mrbc` の命令を[同じ解析器に取り込みます](../src/generated_code.rs)。同じソースと定数の探索範囲で命令を再利用します。クラスへの登録や `method_added` の効果は、Ruby が定義に到達した時点で反映します。

対象は引数が一つで、UTF-8 のソースにインスタンスメソッドの `def` だけが並ぶ場合です。位置情報、マジックコメント、`defined?` など追加の前処理が必要な記述には制約があります。リクエストで届くソース、呼び出し元の `Binding` を使う任意の式、未対応の API は対象外です。

## Ruby で実行して得た状態を Rust に渡す

生成した Ruby は、クラス定義、継承、メソッド呼び出しを CRuby 上で実行します。定数参照やオブジェクトの変更を元の命令位置と対応付け、初期化後のクラス、メソッド、クロージャ、オブジェクトの参照関係を IR に保存します。たとえば Sinatra のルート宣言はこの段階で実行されます。

初期化中に `caller` や `caller_locations` が呼ばれると、[ソース位置の復元処理](../compiler/ruby/capture/native_source.rb)が `mrbc -g` の行番号表を使って、生成した Ruby のフレームを元のファイル名と行番号に対応付けます。たとえば継承時のフックから、別のファイルで定義されたサブクラスの定義位置を取得できます。遅延ロードで追加したファイルにも同じ対応付けを行います。変換したメソッドやブロックの `source_location` は、`Method`、`UnboundMethod`、`Proc` が参照する本体の定義位置を返します。同名のメソッドを再定義しても、先に取得した `Method` の定義位置は変わりません。ネイティブ呼び出しや `eval` 由来のフレームは、CRuby で直接実行した場合と異なることがあります。

引数が既知の UTF-8 文字列なら、ビルド時にファイルを開かずに `File.dirname`、`File.join`、`File.expand_path` を計算できます。`expand_path` では絶対パスか絶対指定の基準ディレクトリが必要で、ホームディレクトリの展開は対象外です。得られたパスはビルド時のテンプレート探索に使えます。

リクエスト時にも、文字列を並べた引数や配列を `File.join` に渡せます。たとえば Sinatra は、リクエストのホスト名と記事のパスから転送先の絶対 URL を組み立てます。Wasm は Ruby と同じ規則で区切り文字を処理し、引数の順に NUL バイトとエンコーディングの互換性を検査します。

エントリーファイルのディレクトリ配下を指す既知の UTF-8 絶対パスでは、`File.exist?`、`File.file?`、`File.directory?` もビルド時に評価できます。パスは正規化済みで、配下のシンボリックリンクを経由しないものに限ります。ビルド結果を再利用する前に判定結果を再確認します。配布後の Worker はビルド時の判定結果を使い、ビルド環境のファイルシステムにはアクセスしません。

初期化中に読み込んだ C 拡張は Wasm に含まれません。たとえば `OpenSSL::Digest::SHA256.hexdigest` を初期化時に呼ぶと、その結果を文字列として保存できます。リクエスト処理から同じメソッドを呼ぶ場合は、Rust が Wasm 用の互換実装を選びます。C 拡張の内部状態や任意のメソッドを移植できるわけではありません。`Ruby::Box` はファイルやネットワークへのアクセスを制限しないため、信頼できるコードだけをビルドしてください。

Rust は `prepared.json` にある初期化済みの状態と命令列を起点にします。ルート表のようにすでに決まった値を解析に使い、URL や本文のようにリクエストまで分からない値に必要な処理を Wasm に残します。静的AOTでは、Worker がリクエストを受け取るたびに、ビルド時の初期化を繰り返す必要はありません。

mruby は互換性試験の参照実装にも使います。バイトコード生成に使う `mrbc` と、Ruby の振る舞いを比較するために実行する `mruby` は別の役割です。[Ruby の対応範囲](ruby-compatibility.ja.md)

## 実装を読む

- [依存する Ruby ファイルを調べる処理](../compiler/ruby/chiburu/lib/source_loader_plan.rb)
- [ファイルごとの変換と初期化の組み立て](../compiler/ruby/capture/project_capture.rb)
- [Ruby ファイルの生成](../compiler/ruby/capture/native_rite.rb)
- [初期化中の呼び出しと変数の記録](../compiler/ruby/capture/native_rite_runtime.rb)
- [共通コアの生成](../compiler/ruby/capture/native_core.rb)
- [初期化結果の IR への変換](../compiler/ruby/capture/native_release.rb)
- [Rust のコンパイラを呼ぶビルドタスク](../build/native_static_pipeline.rb)
