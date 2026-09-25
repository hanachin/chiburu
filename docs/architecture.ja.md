[English](architecture.md)

# アーキテクチャ

Chiburuは、汎用Ruby VMをそのまま配るのではなく、アプリケーションに必要な形へ削ります。

## ビルド

```mermaid
flowchart TB
    app["app.rb"]
    rite["RITE"]
    features["feature selection"]
    types["type analysis"]
    reachability["internal Ruby reachability"]
    focus["Chiburu.focus"]
    state["initialization state"]
    phase2["phase 2 specialization"]
    mrb["app/app.mrb"]
    wasm["app/app.wasm"]

    app -->|mrbc| rite
    rite --> features
    rite --> types
    rite --> reachability
    app --> focus --> state --> phase2
    phase2 --> mrb
    phase2 --> wasm
```

第1段階では、アプリと内部Rubyコードから必要なVM機能を選びます。
focusがある場合は初期化を実行し、その状態と残るRITEを使って第2段階でもう一度選択します。

削減対象には次が含まれます。

- Rubyメソッド
- IREP
- Rust側のruntime feature
- 内部Rubyコード
- 型が確定した分岐の一部

## リクエスト実行

```mermaid
flowchart TB
    request["Cloudflare Request"]
    env["rackEnvironment"]
    vm["fresh Wasm instance"]
    read["Host.read(&quot;rack://env&quot;)"]
    app_call["app.call(env)"]
    write["Host.write(&quot;rack://response&quot;, ...)"]
    response["Cloudflare Response"]

    request --> env --> vm --> read --> app_call --> write --> response
```

`WebAssembly.Module`とRITE bytesはWorker module scopeで再利用します。
`WebAssembly.Instance`はリクエストごとに新しく作ります。これにより、Rubyの可変状態をリクエスト間で共有しません。

## Host境界

WasmとJavaScriptの境界は同期Host callです。
Ruby側は`Host.read` / `Host.write`を使います。

複合値は次の型だけを持つ小さなframeで渡します。

- null
- boolean
- integer
- float
- string
- array
- object

JSON parserをVMへ入れないため、Host連携のためのWasmコードを小さく保てます。

## メモリ

VMはGCを持たず、リクエストごとに新しいVMを使います。文字列とcollectionの領域は、小さな初期領域からリクエスト単位のbump領域へ拡張します。Wasmメモリは64KiB単位で増え、全体の標準上限は32MiBです。frame、stack、一部のobject表には固定上限が残ります。確保と失敗時の動作は[メモリ設計](memory.ja.md)を参照してください。

この構成により、サイズと実行資源をアプリケーション単位で管理できます。

## 設計の中心

Chiburuの最適化は「使っているRubyの意味を保ちながら、使わない部分を落とす」ことを中心にします。
静的なRITE解析、型情報、focus時点の状態を組み合わせて、Rubyをアプリケーションの形へ近づけます。
