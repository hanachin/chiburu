[English](whole-coverage.md)

# Ruby対応範囲

Chiburuはmruby 4.0を比較基準にします。
同じRITEを参照mrubyとChiburuで実行し、対象assertの結果を比較します。

## 現在の測定結果

| 範囲 | 通過/対象assert | 状態 |
|---|---:|---|
| Rubyコア | 604 / 604 | 測定対象は通過 |
| 測定済みコア系拡張 25件 | 513 / 513 | 測定対象は通過 |

この数値は測定したassertの結果です。Ruby API全体の網羅率ではありません。

## コア

主な測定対象:

- Array
- Hash
- String
- Integer / Float / Numeric
- Range
- Enumerable
- Class / Module / Object
- Proc / block
- Exception
- Symbol
- Rubyの基本構文

ChiburuはリクエストごとにVMを破棄するため、Ruby GC APIは実行モデルに含めません。
backtrace、C API、`source_location`などの診断・C拡張向け機能もVMの中心から分離しています。

## 測定済み拡張

主なもの:

- array-ext
- catch
- class-ext
- enum-ext
- hash-ext
- kernel-ext
- metaprog
- method
- numeric-ext
- object-ext
- pack
- proc-ext
- sprintf
- string-ext
- struct
- toplevel-ext
- range-ext
- symbol-ext
- compar-ext
- set
- data
- enumerator
- encoding
- time
- strftime

Time、Encoding、Set、Data、Enumeratorもアプリごとのfeature selection対象です。

## アプリ側で確認すること

Chiburuは、アプリが使うRubyだけをVMへ組み込みます。
そのため、互換性はRuby APIだけでなく、選択されたfeatureとVM容量にも依存します。

アプリを確認する基本コマンド:

```sh
rake build
rake test:integration
rake test:vm
```

focusを使う場合:

```sh
rake test:focus
```

mrubyとの比較測定:

```sh
CHIBURU_VM_PROFILE=mruby-test rake test:mruby
```

測定の生データと個別の検証記録は`results/`と`docs/validation/`にあります。
