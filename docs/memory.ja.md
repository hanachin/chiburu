[English](memory.md)

# メモリ確保と上限

Chiburuは、小さな初期領域を使い切ったときだけ追加領域を確保します。
Wasm線形メモリが不足すれば`memory.grow`で64KiB単位に拡張します。
標準の上限は、stackやRITEを含めた線形メモリ全体で32MiBです。

## 確保の仕組み

Rustの標準allocatorは使いません。`runtime/src/memory.rs`のbump allocatorが、
Wasmの`__heap_base`以降を一括管理します。String arena、Hostの返信バッファ、
Array/Hashの要素領域とobject表、Stringの管理表、可変長の作業バッファがこの領域を共有します。

各領域には小さな初期容量があります。String arenaとHost返信は各8KiB、
Array/Hashの要素は各256スロット、Array/Hashのobject表は各32件、String表は512件です。
上限までの領域を起動時に確保する方式ではありません。実際の初期線形メモリは、
選択された機能、RITE、stack、固定表のサイズからlinkerが決めます。

追加領域の末尾にあるブロックはその場で延長できます。それ以外は新しいブロックへコピーします。
容量は原則として倍増し、要求量と残りのメモリ上限で調整します。
移動前の追加ブロックは実行終了まで回収しません。VM値はStringのarena内offsetや
collection IDを持つため、領域の移動後も同じRubyオブジェクトを参照できます。
内部の一時的な読み取りポインタについても、移動前のブロックを残すことで読み取りを維持します。

配列比較の作業領域も、設定上の最大件数ではなく、その時点のArray表の容量に合わせて確保します。

GCはありません。不要になったRubyオブジェクトも実行中は回収しません。
したがって、繰り返し連結や大量の一時オブジェクトは、最終結果より多くのメモリを消費します。
メモリ拡張は長時間動くCLIのGCの代わりにはなりません。

## Webの上限

| 対象 | 標準上限 |
|---|---:|
| Wasm線形メモリ全体 | 32MiB |
| 解析対象のHTTP本文 | 1MiB |
| Rack応答本文の合計 | 8MiB |
| フォーム項目数 | 1024 |
| フォームの入れ子 | 16階層 |
| Host typed frameの入れ子 | 32階層 |

本文上限にはmultipartの境界なども含みます。ファイルpartは引き続き対象外です。
本文上限超過は413、VMの確保失敗は通常のエラー経路で500になります。
確保箇所により既存のVMエラーコード、Host返信エラー、またはメモリ不足を示すtrapを使います。
すべてをRubyの`NoMemoryError`としてrescueできる設計ではありません。

[Cloudflare Workersのメモリ上限](https://developers.cloudflare.com/workers/platform/limits/)
はisolate全体で128MBで、JavaScriptとWasm、同じisolate内の同時リクエストが共有します。
32MiBはJSの解析結果、転送用コピー、応答バッファなどの余地を残すための標準方針です。
Workers実機での同時実行・最大負荷を検証した保証値ではありません。
今回の動作検証はNode.js上で行っています。

## 設定とCLIへの準備

```sh
# Wasm全体の上限を64MiBへ変更する。
CHIBURU_MEMORY_MAX_BYTES=67108864 rake build

# 初期容量を超える確保を無効にする。
CHIBURU_MEMORY_GROW=0 rake build

# アプリ側のWasm最大メモリ指定を外す。
CHIBURU_VM_PROFILE=cli rake build
```

`CHIBURU_MEMORY_MAX_BYTES`は65536の倍数です。0ではlinkerの最大値指定を外します。
`cli` profileはこれに加え、要素数とString管理件数の上限を268435455へ広げます。
Wasm memory32、エンジンやOSの制約は残り、本当に無制限になるわけではありません。
`rake build:cli`では`app.call(argv)`と標準入出力を使えます。ネイティブ版はRustの標準allocatorから追加領域を確保し、古い領域はVM終了まで保持します。上限は追加確保の合計であり、Wasmの線形メモリ全体とは計測範囲が異なります。GCはありません。詳細は[CLI](cli.ja.md)を参照してください。

個別設定は[VM設定](vm-configuration.ja.md)を参照してください。
String/Array/Hashの拡張対象以外には固定表が残っています。
たとえばArray/Hashの作成件数は各1024、通常のuser objectは標準32・最大63件です。
frameやclosureなども従来の設定上限を持ちます。

## 文字列が28bitなのはなぜか

Stringの64bit値に、offset 28bit、byte長28bit、型タグ3bit、
保存先・可変参照・凍結・文字コードの4フラグを収めています。残り1bitは未使用です。
文字列長とString arenaの使用量は256MiB−1までです。
これは線形メモリ全体の上限とは別です。位置と長さを両方32bitに広げる場合は、
別の管理表などへ表現を変更する必要があります。

Array/Hashの開始位置と長さはu32へ拡張しました。Hashではkeyとvalueが各1スロットを使います。
各poolの件数上限と実際のメモリ上限のうち、先に達したものが有効な上限になります。

## Hostとfocus

Hostは`host_reply_set_len`で必要量を予約してから、最新の`memory.buffer`へ書き込みます。
`memory.grow`後は古いJSのArrayBuffer viewを再利用しません。
Hostのサービス処理がRubyの内部ポインタやStringのタグ配置を知る必要はありません。

focusの保存状態も新しいString表現に対応し、復元前にarenaを拡張します。
大きな保存済み文字列は静的な復元用データからコピーし、stack上に巨大な一時配列を作りません。
Hash/Procなどの保存に関する既存の未対応範囲は変わりません。

Webでは各リクエストに新しいVMを作ります。同じWasm instanceの`run`を再実行した場合も、
bumpの使用位置と各poolをリセットし、確保済みのページを再利用します。
Wasmのページ数は減らせません。前回の戻り値やポインタは次の`run`をまたいで保持できません。

検証内容とサイズ差は[過去の検証記録](archive/validation/memory-growth/README.md)にあります。
