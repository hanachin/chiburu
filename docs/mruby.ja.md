[English](mruby.md)

# Chiburu が mruby を使うところ

Chiburu は mruby 4.0 のコンパイラ `mrbc` で Ruby ソースをバイトコードに変換します。ビルド時には、リンクした命令列から Ruby を生成し、CRuby の `Ruby::Box` 内でアプリを初期化します。Rust のコンパイラは、その初期化で得た状態からリクエスト処理を解析します。[アーキテクチャ](architecture.ja.md)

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

Bundler はビルド側で使う Gem とその読み込みパスを解決します。Chiburu は、その情報とアプリのソースを使い、`require` や `require_relative` で参照されるファイルを調べます。図は処理の依存関係を示しています。実際の Rake タスクでは、ERB 展開や `config.ru` の前処理を先に行う場合もあります。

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

同じ変数を捕捉したクロージャは、リクエスト内でその変数への書き込みを共有します。リクエスト中に新しい文字列を Ruby として評価することはできません。

## Ruby で実行して得た状態を Rust に渡す

生成した Ruby は、クラス定義、継承、メソッド呼び出しを CRuby 上で実行します。定数参照やオブジェクトの変更を元の命令位置と対応付け、初期化後のクラス、メソッド、クロージャ、オブジェクトの参照関係を IR に保存します。たとえば Sinatra のルート宣言はこの段階で実行されます。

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
