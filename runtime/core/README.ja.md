[English](README.md)

# 内部Rubyメソッド

VM内部の反復・Enumerable処理を実装するソースです。プロジェクトのルートで`rake core:build`を実行して生成します。`rake build`からも呼ばれます。

`iteration*.rb`には反復、count、find、reduce、loopの16通りと、Enumerable構成があります。機能選択に応じてテーブルを使い分けます。各ソースは独立しているため、共通メソッドを修正するときは各構成へ反映してください。これらはビルド入力です。

`iteration-enumerable.rb`は`lib/chiburu/tasks.rb`に列挙した反復・拡張ソースを連結して生成します。直接編集しないでください。`lib/chiburu/core_selection.rb`は公開名を内部IREP番号へ対応づけます。子ブロックも番号を使います。内部メソッドを追加したら、この対応表も更新してください。

Rakeがmrbc 4.0.0で各構成をRITEへ変換します。`Chiburu::Core`が`iteration*.rs`のバイト配列・IREPテーブルと命令一覧JSONを生成します。これらの生成物はソース配布物に含めません。

非公開の`__vm_*`はVMの基本処理を呼び出すための補助メソッドです。内部の呼び出しには通常のメソッドフレームを使い、ユーザーのメソッド検索とは分離します。修正後は`rake build test`でブロックの制御、入れ子のIREP情報、機能選択を確認してください。内部名はアプリ向けAPIではありません。
