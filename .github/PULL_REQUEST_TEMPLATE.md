## Summary / 概要

<!-- Briefly describe what this PR does and why. / この PR の変更内容と目的を簡潔に記載してください。 -->

## Related Issue / 関連 Issue

<!-- Closes #123 / Refs #123 -->

## Changes / 主な変更点

-
-

## Quality Checklist / 品質チェックリスト

Please verify all applicable items before requesting a review. / レビュー依頼前に以下の項目をご確認ください。

- [ ] `mix format --check-formatted` passes / フォーマット確認がパスしている
- [ ] `mix compile --warnings-as-errors` passes with zero warnings / 警告ゼロでコンパイルがパスしている
- [ ] `mix assets.build` and `node --test test/js/*.mjs` pass / フロントエンドアセットビルドおよびクライアント側 JS 単体テスト一式がパスしている
- [ ] `MOSA_BIN_PATH=... mix test` passes (all tests) / 実 `mosa`・`mosatest`・`mosac` バイナリ環境で全テストがパスしている
- [ ] `MOSA_BIN_PATH=/nonexistent mix test` passes (`:requires_mosa` / `:requires_mosatest` / `:requires_mosac` tests cleanly skipped) / 外部バイナリ非依存テストのみでパスしている
- [ ] `MOSATEST_BIN_PATH=/nonexistent mix test` passes (`:requires_mosatest` tests cleanly skipped) / `mosatest` 非依存テストでパスしている
- [ ] `MOSAC_BIN_PATH=/nonexistent mix test` passes (`:requires_mosac` tests cleanly skipped) / `mosac` 非依存テストでパスしている
- [ ] Added or updated `ExUnit` tests (tagged with `:requires_mosa` / `:requires_mosatest` / `:requires_mosac` as applicable) / `ExUnit` テストを追加・更新した（実バイナリ依存テストへ `:requires_mosa` / `:requires_mosatest` / `:requires_mosac` を適切に付与した）
- [ ] No changes are required to the `mosa-prolog` core repository / `mosa-prolog` 本体リポジトリへの変更を前提としていない
- [ ] Read [CONTRIBUTING.md](https://github.com/SilentMalachite/mosa_ide/blob/main/CONTRIBUTING.md) and agree that contributions are licensed under [Apache License 2.0](https://github.com/SilentMalachite/mosa_ide/blob/main/LICENSE) / [CONTRIBUTING.md](https://github.com/SilentMalachite/mosa_ide/blob/main/CONTRIBUTING.md) を確認し、[Apache License 2.0](https://github.com/SilentMalachite/mosa_ide/blob/main/LICENSE) でのライセンスに同意している
