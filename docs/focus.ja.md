[English](focus.md)

# Chiburu.focus

`Chiburu.focus`は、アプリケーション初期化と実行処理の境界です。

```ruby
app = App.new
Chiburu.focus
Chiburu.run(app)
```

通常のRuby実行では`nil`を返します。ビルド時には、この位置まで初期化を実行して状態を取得します。

## 何を最適化するか

focus後のビルドは、次を使って第2段階のVMを作ります。

- focus時点の状態
- focus後に残るRITE
- TypeVMの型情報
- 内部Rubyコードの到達可能性
- Host/RBSから分かる型

この情報から、不要なメソッド、IREP、ランタイム機能を削ります。

## 置く場所

focusはトップレベルに1回置きます。

```ruby
config = Config.new
routes = Routes.new
app = App.new(config, routes)

Chiburu.focus
Chiburu.run(app)
```

初期化で作った設定やクラス定義を境界の前に置きます。リクエストごとに変わる処理を境界の後に置きます。

## ビルド設定

| 設定 | 動作 |
|---|---|
| `CHIBURU_FOCUS=auto` | focusがあれば特殊化し、使える成果物を出力する |
| `CHIBURU_FOCUS=off` | 通常版を出力する |
| `CHIBURU_FOCUS=required` | 特殊化をビルド条件にする |

```sh
rake build
CHIBURU_FOCUS=required rake build
```

結果は`results/build.json`の`focus_build`に記録します。

ネイティブCLIの`rake build:cli`でも同じモードとsnapshot・解析を使います。
CLIの結果は`results/cli-build.json`の`focus`に記録します。captureもネイティブで実行し、
focus前のHost入出力は実行しません。詳しくは[CLIのfocus](cli.ja.md#focus)を参照してください。

主なstatus:

- `specialized`: focus後の特殊化版を使用
- `ordinary`: 通常版を使用
- `fallback`: autoで通常版を使用

## 現在の境界

ビルド解析は、トップレベルの直接的な`Chiburu.focus`または`Chiburu.focus()`を対象にします。
保存形式は、focus後の再開に必要な値を小さく保てる構成を対象にします。

この境界を明確にすることで、初期化に必要なRubyと、リクエスト処理に必要なRubyを分けて削減できます。
