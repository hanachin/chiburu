[English](ruby-compiler-layout.md)

# Ruby コンパイラのソース配置

ルートの `pnpm-workspace.yaml` に、WIT ホスト、JS 整形ツール、Hello、記事 API、Sinatra ブログを登録した。pnpm 12.28.0 で `pnpm install --frozen-lockfile` を実行すると、5パッケージがルートの `pnpm-lock.yaml` から依存関係を解決する。Nix を使わない場合も、Corepack があれば `corepack pnpm install --frozen-lockfile` で同じ版を実行できる。

## ビルドで使うコード

| ディレクトリ | 役割 | 利用箇所 |
| --- | --- | --- |
| `compiler/ruby/capture/` | 初期化の実行、コアとアプリの保存、Ruby IR の準備 | `rake prepare`、Ruby ソースからの `rake static:release` |
| `compiler/ruby/host/` | Rack 入口、WIT 契約、正規表現・URI などのホスト実装 | 初期化、Rust コンパイル、配布 JS、参照 VM |
| `compiler/ruby/emission/` | Ruby 側の Wasm 生成と生成結果の検証 | Ruby 側の `rake build`、`rake static:reference` と VM プロバイダー |
| `compiler/ruby/chiburu/source-loader/` | 呼び出し時の型・例外の解析と標準 RBS の戻り値契約 | Ruby 側の到達性解析。ソース一覧にも登録済み |

`compiler/ruby/host/tests/` と `compiler/ruby/host/fixtures/` はホストの検証用。通常ビルドのソース一覧から除外した。参照 VM と選択式の VM プロバイダーはビルド手順と回帰試験があるため維持する。
