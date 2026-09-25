[English](notices.md)

# ライセンスと第三者ソフトウェア

Chiburuは、アプリに必要な機能を選ぶ小さなRuby VMです。Web Hostと単体CLIを同じVM設計で提供します。

| 対象 | 扱い |
|---|---|
| Chiburu | MIT License。[`LICENSE`](../LICENSE)を参照。 |
| mruby 4.0.0 | 外部ビルドツール兼、互換性の基準。 |
| mruby-regexp 4.1.0-rc2のテスト | mrubyライセンスとともに参照用テストを保持。 |
| libm 0.2.16 | flakeが取得。一部の生成WASMへリンクする。 |
| oniguruma-to-es 4.3.6と依存パッケージ | Regexpをビルド時に変換するMITライセンスのnpmパッケージ。`pnpm-lock.yaml`で固定する。Worker実行時には含めない。 |

保持する通知の全文は[`THIRD_PARTY_LICENSES`](../THIRD_PARTY_LICENSES)にまとめています。
第三者コードを含む成果物を再配布するときは、このファイルも保持してください。

## 謝辞

Rubyの仕様と互換性の基準にはmrubyを使用しています。RubyをCloudflare Workersで動かす展望は、udzuraさんのmruby/edgeの活動から着想を得ました。
