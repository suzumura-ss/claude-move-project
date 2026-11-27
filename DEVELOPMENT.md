# clamp（fork 版）を育てる手順

[suzumura-ss/claude-move-project](https://github.com/suzumura-ss/claude-move-project)（本家 [wsagency/claude-move-project](https://github.com/wsagency/claude-move-project) の fork）を自分用に改良し、配るときの運用。

## 入れる・更新する

配るのは GitHub Releases に添付した `clamp`。リリースの作り方は [下記](#リリースする)。

| 環境 | 入れ方 | 更新 |
|---|---|---|
| macOS / Linux / WSL | mise（下記） | `mise upgrade` |
| Windows（Git Bash） | 最新リリースから `curl`（下記） | 同じ `curl` をもう一度 |

WSL と Windows の `~/.claude` は別物。Claude Code を使っている側の環境で clamp を動かす。

### macOS / Linux / WSL（mise）

```bash
mise use -g "github:suzumura-ss/claude-move-project[asset_pattern=clamp,format=raw,bin=clamp]@latest"
```

- 添付ファイルの名前に OS・アーキテクチャが入っていないので、`asset_pattern=clamp` が必要（無いと「No matching asset found」になる）。`format=raw` はアーカイブとして展開せずにそのまま入れる指定。
- 本家版を brew で入れている場合は、先に外す（同じ `clamp` が PATH で重なる）。

  ```bash
  brew uninstall wsagency/tap/clamp; brew untap wsagency/tap
  ```

- 公開されたばかりのリリースは、すぐには `mise upgrade` に出てこない。理由は 2 つある。
  - mise の既定の `minimum_release_age` で、公開直後のリリースがしばらく隠される。
  - mise は GitHub API の応答をキャッシュしていて、リリース前の一覧を使い続ける。`mise cache clear <ツール>` では消えない（消えるのはバージョン一覧のキャッシュだけで、API の応答はキャッシュの場所の `github/` の下に残る）。キャッシュの場所は `mise cache path` で分かり、Linux / WSL は `~/.cache/mise`、macOS は `~/Library/Caches/mise`。
    - リリース前に一度でも mise で試していると、その時点の一覧が残る。`mise use ...@latest --minimum-release-age 0` でも古い一覧の最新が入る（macOS の erina で、1.5.1 の公開前に作られたキャッシュのせいで 1.5.0 が入った）。

  時間が経てば `mise upgrade` だけで上がる。すぐ上げたいときは、この fork の分の API キャッシュを消してから、待ち時間を 0 にして上げる（設定の `version = "latest"` はそのまま）。

  ```bash
  rm -f "$(mise cache path)"/github/https-api-github-com-suzumura-ss-claude-move-project-*
  ```

  ```bash
  mise upgrade "github:suzumura-ss/claude-move-project" --minimum-release-age 0
  ```

  `mise use -g "...@<バージョン>"` でも入るが、設定がそのバージョンに固定され、以後 `mise upgrade` で上がらなくなる。

### Windows（Git Bash）

Git Bash には mise の bash スクリプト向けの仕組みが無いので、最新リリースの `clamp` を直接取る。Git Bash では Windows を自動で判定するので、`--encoding windows` は付けなくてよい。

```bash
mkdir -p ~/bin && curl -fsSL https://github.com/suzumura-ss/claude-move-project/releases/latest/download/clamp -o ~/bin/clamp && chmod +x ~/bin/clamp
```

Git for Windows の既定の設定（`/etc/profile.d/env.sh`）で `~/bin` は PATH に入っている。

## ブランチとリモート

| ブランチ | 役割 |
|---|---|
| `main`（fork の既定） | 自分用の本流。リリースのタグはここに打つ |
| `windows-support` など | 本家へ PR を出すためのトピックブランチ。本家の `main` から切る |

| リモート名 | 向き先 |
|---|---|
| `fork` | 自分の fork（suzumura-ss/claude-move-project）。push 先 |
| `origin` | 本家（wsagency/claude-move-project）。取り込み元・PR 先 |

## 新しい端末で作業を始める

リモート名を上の表にそろえて clone する。

```bash
git clone -o fork git@github.com:suzumura-ss/claude-move-project.git
```

```bash
cd claude-move-project && git remote add origin https://github.com/wsagency/claude-move-project.git && git fetch origin
```

## 自分用に改良する

1. `main` で変更する。

   ```bash
   git switch main && git pull
   ```

2. テストを通す。Linux と Git Bash の両方で通すのが望ましい（Git Bash でしか動かないテスト、Linux でしか動かないテストがある）。

   ```bash
   ./test.sh
   ```

   1 つだけ動かすとき:

   ```bash
   ./test.sh <テスト名>
   ```

3. コミットして fork に push する。

   ```bash
   git push fork main
   ```

4. 配るときはリリースする（下記）。push しただけでは、各端末の clamp は変わらない。

## リリースする

1. `clamp` の `VERSION` を上げてコミットし、push する（番号は semver。`1.5.1-x` のような形は mise が既定で除外する）。
2. `v` + `VERSION` のタグを打って push する。

   ```bash
   git tag -a v<VERSION> -m "clamp <VERSION>" && git push fork v<VERSION>
   ```

3. `.github/workflows/release.yml` が、タグと `VERSION` の一致を確かめ、`./test.sh` を通し、`clamp` を添付したリリースを作る。結果は次で確かめる。

   ```bash
   gh run list -R suzumura-ss/claude-move-project --workflow release.yml --limit 1
   ```

4. 各端末で更新する（[入れる・更新する](#入れる更新する)）。mise はリリース直後だと上がらないので、すぐ上げるときは [mise の注意](#macos--linux--wslmise) の手順で上げる。

## 本家の更新を取り込む

```bash
git switch main && git fetch origin && git merge origin/main
```

衝突したら解消し、`./test.sh` を通してから push する。

```bash
git push fork main
```

## 本家へ PR を出す

自分用の変更が混ざらないよう、本家の `main` から切ったブランチで作業する。

1. ブランチを切る。

   ```bash
   git switch -c <ブランチ名> origin/main
   ```

2. 変更する。`main` にある変更を出すときは、該当コミットを `git cherry-pick` で持ってくる。`VERSION` の変更、リリースのワークフロー、この DEVELOPMENT.md は fork 専用なので持っていかない。

3. fork に push する。

   ```bash
   git push -u fork <ブランチ名>
   ```

4. 本家に PR を出す。

   ```bash
   gh pr create --repo wsagency/claude-move-project --base main --head suzumura-ss:<ブランチ名>
   ```

`windows-support` は、本家で未マージの #12・#16 と Windows（Git Bash）対応をまとめたブランチ（`f13313d` まで。PR は未提出）。その後の `--remove` の改良、`--verify` の修正、Claude Desktop の記録への対応は `main` にしか無い。
