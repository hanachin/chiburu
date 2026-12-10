[English](mruby.md)

# Chiburu が mruby を使うところ

Chiburu は mruby 4.0 のコンパイラ `mrbc` で Ruby ソースをバイトコードに変換します。ビルド時の初期化は、CRuby 上で動く Chiburu の Ruby 製インタープリターが担当します。Rust のコンパイラは、その初期化で得た状態からリクエスト処理を解析します。[アーキテクチャ](architecture.ja.md)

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
    Init["Ruby 製インタープリターで初期化"]
    Prepared["prepared.json"]
    Rust["Rust でリクエスト処理を解析・Wasm を生成"]

    Gemfile --> Bundler -->|"Gem のソースを探すパス"| Loader
    App --> Loader
    Loader -->|"アプリと依存先の Ruby ソース"| Prep
    Prep --> Mrbc --> Bundle
    Bundle --> Init --> Prepared --> Rust
```

Bundler はビルド側で使う Gem とその読み込みパスを解決します。Chiburu は、その情報とアプリのソースを使い、`require` や `require_relative` で参照されるファイルを調べます。図は処理の依存関係を示しています。実際の Rake タスクでは、ERB 展開や `config.ru` の前処理を先に行う場合もあります。

`mrbc` は Ruby のファイルを一つずつ、RITE 形式に変換します。Chiburu はバイトコードをまとめ、各ファイルのパスと先頭の命令列を対応付けます。初期化中に `require` が呼ばれると、その表からバイトコードを探して実行し、読み込み済みかどうかを記録します。Gemfile にある Gem を利用できるかは、アプリが使う Ruby の機能やライブラリに依存します。C 拡張が必要な場合は、Chiburu に対応する実装が必要です。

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

## Ruby で実行して得た状態を Rust に渡す

初期化を担当する `InitializationVM` は、RITE の命令を Ruby で解釈します。クラス定義、メソッド登録、定数の読み書き、ブロックの実行などを行い、Chiburu が管理するオブジェクトやメソッド表に結果を残します。たとえば Sinatra のルート宣言は、初期化中に Ruby のメソッド呼び出しとして実行されます。宣言をコンパイラが個別に読み取る必要はなく、実行後のルート表と処理本体を解析に渡せます。

この構成に必要なのは、初期化の意味を再現し、結果を取り出せる Ruby 製インタープリターです。mruby 本体の C 製 VM をビルド時の実行器として組み込む工程はありません。Chiburu 自身が値や読み込み状態を管理するため、初期化で作られた値と、その値を参照するメソッドやブロックを Rust が読める形で保存できます。

Rust は `prepared.json` にある初期化済みの状態と命令列を起点にします。ルート表のようにすでに決まった値を解析に使い、URL や本文のようにリクエストまで分からない値に必要な処理を Wasm に残します。静的AOTでは、Worker がリクエストを受け取るたびに、このリポジトリの初期化用インタープリターを動かす必要はありません。

mruby は互換性試験の参照実装にも使います。バイトコード生成に使う `mrbc` と、Ruby の振る舞いを比較するために実行する `mruby` は別の役割です。[Ruby の対応範囲](ruby-compatibility.ja.md)

## 実装を読む

- [依存する Ruby ファイルを調べる処理](../compiler/ruby/chiburu/lib/source_loader_plan.rb)
- [ファイルごとの変換と初期化の組み立て](../compiler/ruby/capture/project_capture.rb)
- [初期化インタープリター](../compiler/ruby/capture/initialization_vm.rb)
- [Rust のコンパイラを呼ぶビルドタスク](../build/native_static_pipeline.rb)
