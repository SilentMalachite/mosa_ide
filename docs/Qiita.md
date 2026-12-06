<!--
Qiita 投稿用メタ情報（投稿時に適宜調整してください）
推奨タグ: Elixir, Phoenix, LiveView, Prolog, MonacoEditor
-->

# 処理系本体に手を入れず、Phoenix LiveViewとElixir PortでPrologのWeb IDE（mosa_ide）を作った

この記事はアドベントカレンダー向けの技術記事です。

ISO/IEC 13211-1準拠の自作Prolog処理系[Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog)（`mosa 0.5.x`）を対象に、ローカル環境専用のWeb IDE「[`mosa_ide`](https://github.com/SilentMalachite/mosa_ide)」を作りました。

処理系本体のコードには一切手を加えていません。
Phoenix LiveViewとElixirの`Port`だけで組んでいます。

手元のCLI処理系にブラウザのIDEを被せたいとき、処理系側にLanguage ServerやHTTP APIを生やすのが正攻法に思えます。
しかし、既存のCLIバイナリ（`mosa`・`mosatest`・`mosac`）を外部プロセスとして制御するだけでも実用的なIDEを作れました。

コード編集とクエリ実行はもちろん、テスト実行・対話デバッグ・ネイティブビルド・入力補完まで動きます。

この記事では、全体のアーキテクチャと、外部プロセス制御やエディタ統合で直面した課題への対処を紹介します。

## 処理系本体は無改造、DBなしのPhoenix LiveViewで完結させる構成

`mosa_ide`は個人の手元で動かすローカル専用ツールです。

そのため、プロジェクト生成時からデータベースを外しました（`mix phx.new mosa_ide --no-ecto`）。
認証や永続ストレージの複雑さを持ち込まない設計です。

動作要件はElixir 1.18以降（Erlang/OTP 27以降）、Phoenix 1.8以降、ローカルに配置した`mosa 0.5.x`のバイナリ群です。

全体の構成は次のようになっています。

```mermaid
flowchart TB
    subgraph Browser["ブラウザ"]
        UI["Monaco Editor (入力補完) + クエリ / デバッグ / テスト / ビルド UI"]
    end

    subgraph Web["Phoenix Web 層"]
        LV["EditorLive (LiveView)"]
        CC["CompletionController"]
        BC["BuildArtifactController"]
    end

    subgraph Core["Elixir プロセス管理・キャッシュ層"]
        CL["CompletionLoader (:persistent_term キャッシュ)"]
        CAT["CompletionCatalog (静的カタログ + stdlib 統合)"]
        SESS["Session (GenServer / 常駐 REPL 制御)"]
        DBG["DebugSession (GenServer) + TraceParser"]
        TR["TestRunner (隔離実行 / stdout・stderr 分離)"]
        BLD["Builder (隔離ビルド / ツリー一括停止)"]
        ART["BuildArtifactStore (256bit トークン / TTL 保管)"]
    end

    subgraph Local["ローカルバイナリ (mosa 0.5.x)"]
        MOSA_R["mosa (常駐 REPL)"]
        MOSA_D["mosa (対話デバッガ)"]
        MOSA_T["mosatest (テストランナー)"]
        MOSA_C["mosac (+ C++20 ツールチェーン)"]
    end

    UI <-->|"WebSocket (実行・リセットのみ)"| LV
    UI -->|"GET /editor/completions (ETag / 304)"| CC
    UI -->|"GET /builds/:token/download"| BC

    CC --> CL
    CL --> CAT
    BC --> ART

    LV --> SESS
    LV --> DBG
    LV --> TR
    LV --> BLD
    LV --> ART

    SESS <-->|"Elixir Port"| MOSA_R
    DBG <-->|"Elixir Port"| MOSA_D
    TR <-->|"Elixir Port (POSIX sh)"| MOSA_T
    BLD <-->|"Elixir Port (POSIX sh)"| MOSA_C
```

Phoenix LiveViewを選んだ最大の理由は、画面と外部OSプロセスの生存期間を1対1で結びつけやすい点です。

LiveViewの1画面はBEAM上の1プロセスとして動作します。
ブラウザのタブが開いたときに専用セッションを起動し、タブが閉じたらプロセス監視（`Process.monitor/1`）と`terminate/2`でOSプロセスや一時ディレクトリを片付けられる仕組みです。

注意点もあります。

LiveViewの`mount/3`は2回呼ばれる仕様です。
初期表示の静的HTMLレンダリング（`connected?(socket) == false`）と、WebSocket接続後のマウント（`connected?(socket) == true`）の2回です。

ここで素直に外部プロセスを起動すると、1回のページ表示で不要な`mosa`が生まれてしまいます。
そのため、`connected?(socket)`が真になってからセッションを起動するようにしました。

セキュリティ面の前提も明確にしています。

ローカルの`mosa`や`mosatest`では、`open/3`などのファイル入出力述語が起動ユーザー権限で動作します。
安全のため、`dev`と`prod`の両方で既定のバインド先を`127.0.0.1`に限定しました。
WebSocketの接続元オリジンも`localhost`と`127.0.0.1`のみ許可しています。

## 非TTYのパイプ越しに常駐REPLの出力境界を判定する仕組み

外部バイナリをElixirの`Port`で常駐起動するとき、最初にぶつかる壁があります。
「どこまでが1回のクエリの出力なのか」という境界判定です。

通常の端末（TTY）なら、人間がプロンプトを見て終わりを判断できます。
しかしElixirの`Port`は、非TTYの標準入出力パイプで接続する仕組みです。

さらにPrologのREPLには厄介な挙動が2つあります。

1つは、ユーザーコードが`write/1`でプロンプトに似た文字列を出力し得る点です。
もう1つは、複数解を持つクエリが選択点待ち（`;`かEnterの入力待ち）で止まる点です。
単純に`" ?- "`を探すだけでは、誤判定やハングを避けられません。

`mosa_ide`の`MosaIde.Session`（`GenServer`）では、この問題を3つの仕組みで解いています。

### 1. `MOSA_TRANSCRIPT=1`によるREPL維持とバージョン検証

Mosaにはテスト用途の環境変数`MOSA_TRANSCRIPT=1`があります。
これを付与して起動すると、非TTY環境でも対話REPLモードを維持できます。

起動時には、まず`mosa --version`を実行して対応バージョン（`mosa 0.5.x`）かを確認します。
出力形式の前提が崩れていないかを最初に検証するためです。

### 2. 連番センチネルマーカーによる出力境界の判定

クエリごとに連番のセンチネルマーカーを続けて流し込みます。
実際の`MosaIde.Session`では、次のようにコマンドを組み立てています。

```elixir
next_seq = state.seq + 1
marker = "__MOSA_IDE_SENTINEL_#{next_seq}__"
marker_cmd = "write(user_output, '#{marker}'), nl(user_output), flush_output(user_output)."

# 複数解で選択点待ちになっても `\n` で打ち切ってからセンチネルを実行させる
payload = "#{command}\n\n#{marker_cmd}\n"
```

クエリ本体とセンチネルコマンドの間に空行（`\n\n`）を挟んでいるのが肝心です。

クエリに複数解があって選択点待ちになっても、後続の改行で選択を確定できます。
その直後のトップレベルでセンチネルが動く流れです。

受信側では、センチネルのエコーから`marker`の出力、`true.\n?- `までの完全な末尾を照合します。
通常終了と選択点経由の終了を区別した上で、結果本文を切り出す実装です。

### 3. 暴走時の`SIGKILL`強制停止と自動復旧

無限ループ対策として、クエリには既定5秒のタイムアウトと1 MiBの出力上限を設けました。
`mosa`側にも`--heap-max`で256 MiBのヒープ上限を渡しています。

Elixirの`Port.close/1`は標準入力を閉じるだけです。
無限ループに陥った外部プロセスまでは止められません。

タイムアウト・出力超過・「停止 / リセット」操作が起きたときは、保持しているOS PIDへ`SIGKILL`を送ります。
直後に新しい`mosa`を起動し直すため、セッションは自動で復帰します。

エディタ上のコードを読み込む`consult`にも一工夫を入れました。

セッションごとに乱数トークン付きの一時ディレクトリ（パーミッション`0o700`）を排他作成します。
そこへ`main.pl`を書き出し、トップレベル単体の`consult('main.pl').`として実行する仕組みです。
セッション終了時にディレクトリごと消えるため、複数タブを開いても衝突しません。

## 毎文字の通信を捨て、Monacoと2層辞書で日本語Prolog補完を動かす

LiveViewでコードエディタを作るとき、テキストエリアの`phx-change`で毎文字サーバーへ送ると重くなります。
入力遅延が目立ち、WebSocket帯域も無駄に消費します。

`mosa_ide`では`live_monaco_editor`を採用し、文字入力をブラウザ側のMonaco Editorで完結させました。

編集中の中身はクライアント側の`sessionStorage`に自動退避します。
LiveViewサーバーへコードを送るのは、実行・テスト・デバッグ・ビルドなどの操作時だけです。
この割り切りで、デスクトップエディタに近い打鍵感を保てます。

一方で、Prolog特有の構文や日本語述語に対応した入力補完には工夫が必要でした。

Mosa PrologはISO組み込み述語に加え、標準ライブラリや日本語識別子を扱えます。
そこで、サーバー側とクライアント側で役割を分けた**2層ハイブリッド辞書**を設計しました。

まずサーバー側には、静的辞書を担う`MosaIde.CompletionCatalog`と動的抽出を担う`MosaIde.CompletionLoader`を置きました。

静的カタログは、`mosa 0.5.x`準拠の組み込み述語・制御構文・ディレクティブ・算術関数・主要標準ライブラリを保持します。
動的抽出では、ローカルの`MOSA_LIB`や`mosa`周辺の`lib/`から`.pl`ファイルを安全に走査する仕組みにしました。
`:- module/2`のエクスポート定義や`op/3`、DCGの`//N`記法を抽出し、静的カタログへ重ねます。

ライブラリが見つからない環境でも、静的カタログへ自動でフォールバックする仕組みです。

配信を担う`CompletionController`では、対象ディレクトリのSHA-256フィンガープリントとJSON、`ETag`を`:persistent_term`へキャッシュしました。
`GET /editor/completions`では`ETag`と`304 Not Modified`で定数時間応答を実現しています。
変更がない再読み込みでは`:persistent_term.put/2`を省き、BEAMの不要な全プロセスGCを避けました。

ブラウザ側の`assets/js/prolog_completion.js`では、Monacoに独自言語`"mosa-prolog"`を登録しています。

カーソル位置の文脈（ディレクティブ、`library(...)`、`module:predicate`、一般ゴール）を判定し、候補を絞り込みます。
Prologでは大文字や`_`で始まる識別子が変数です。
そのため`[A-Z_]`始まりでは補完を抑止し、`triggerCharacters`にも`_`を含めません。

編集中のバッファからユーザー定義述語もリアルタイムに拾います。
巨大なファイルを貼っても重くならないよう、`WeakMap`によるモデル版数キャッシュと200,000文字の走査上限も設けました。

Prologの字句規則は落とし穴が多い領域です。

シングルクォート内の`'/*'`や、ユニブ演算子`=..`末尾のピリオドを誤判定しやすい特徴があります。
日本語識別子と全角空白・句読点の境界も厳密に扱う必要があります。

これらを安全に検証するため、クライアント側の補完ロジックは純粋なESモジュールへ切り出しました。
Node.js標準の`node --test`で単体テストを回せる構成です。

## テスト・対話デバッグ・ネイティブビルドまで隔離と強制停止で守り切る

エディタとREPLだけのMVPが動いたあと、3つのパネルを段階的に追加しました。
テスト結果・デバッガ・ビルドの3つです。

いずれも外部ツールを実行するため、共通の保護基盤を`MosaIde.ProcessHelper`へ集約しています。

### テストランナー連携（`mosatest`）

`MosaIde.TestRunner`は、編集中の`test/3`スイートを隔離した一時ディレクトリで非同期実行します。

ここではPOSIXシェル経由で、標準出力（`Port`）と標準エラー出力（一時ファイル）を完全に分離しました。
テスト内で改行なしの`write/1`が走っても、標準エラーの診断行と混ざらず正確にパースできます。

なお、`mosatest`は`--heap-max`の対象外です。
そのため既定10秒のタイムアウト、1 MiBの出力上限、`ulimit -f`による書き込み制限で保護しています。

### 対話デバッガの可視化（`MosaIde.DebugSession` / `TraceParser`）

デバッグ操作を始めたときだけ、通常実行のREPLとは別に2つ目の`mosa`をオンデマンド起動する設計です。

Prologのデバッガは、Byrdのボックスモデルに基づく5種類のポートを出力します。
Mosa Prologはロケールに応じ、英語（`Call` / `Exit` / `Redo` / `Fail` / `Exception`）と日本語（`呼出` / `成功` / `再試行` / `失敗` / `例外`）の両方を出力する仕様です。

`MosaIde.TraceParser`は、日英両方の出力とゴールスタック（`g`）をパースする純粋関数モジュールです。

UIの「デバッガ」タブでは、呼び出し深さに応じたインデント表示に対応しました。
ステップ操作（`c` / `s` / `l` / `r` / `f` / `g` / `w` / `n` / `a`）と選択点操作（`;` / Enter）もボタンから実行できます。

### ネイティブビルド連携（`mosac`）と成果物の安全な配信

`mosac`は、PrologコードからC++20コンパイラ経由でネイティブ実行ファイルを生成するツールです。

ここで厄介なのがプロセス停止です。
`mosac build`は内部で`clang++`や`g++`、CMake、リンカなどの子プロセスを立ち上げるためです。
親プロセスだけ止めても、コンパイラが裏で走り続けることがあります。

そこで`MosaIde.Builder`では、タイムアウト（既定60秒）や中断時に`ps`で対象`os_pid`配下の子孫プロセスを辿ります。
単一の`kill -9`呼び出しでプロセスツリーを一括停止する仕組みです。
`TMPDIR`も専用の一時ディレクトリへ向け、終了後にキャッシュごと`File.rm_rf/1`で消去します。

生成されたバイナリは、一時ディレクトリから直接は配信しません。
専用の`MosaIde.BuildArtifactStore`（`GenServer`）へ移管して保管します。

成果物は乱数ファイル名・パーミッション`0o600`で保存し、256bitの不透明トークンを発行します。
`GET /builds/:token/download`から、`application/octet-stream`と`nosniff`付きで配信する設計です。

既定TTLは10分で、最大32件・所有者あたり3件・総量256 MiBの上限を設けました。
所有するLiveViewタブが閉じたら即座に削除します。
出力ファイル名は日本語にも対応しつつ、NFC正規化と文字種ホワイトリストでパストラバーサルを防いでいます。

## ローカルで動かしてみる

データベースの準備はいりません。
手元にElixir 1.18+と展開済みの`mosa 0.5.x`バイナリがあれば起動できます。

```sh
# リポジトリの取得
git clone https://github.com/SilentMalachite/mosa_ide.git
cd mosa_ide

# 依存関係の取得とアセットビルド
mix setup

# mosa バイナリを指定して開発サーバーを起動
MOSA_BIN_PATH="$HOME/mosa-0.5.2-macos-arm64/bin" mix phx.server
```

ブラウザで`http://localhost:4000/editor`を開くと、サンプルコードとクエリが読み込まれた状態で立ち上がります。

`mosatest`と`mosac`は、`MOSA_BIN_PATH`と同じディレクトリにあれば自動で解決する仕組みです。
補完用の標準ライブラリも、`mosa`周辺の`lib/`や`../lib`、または環境変数`MOSA_LIB`から自動探索します。

テストスイートは、`mosa`がない環境（CIなど）でも動くように設計しました。
`:requires_mosa`・`:requires_mosatest`・`:requires_mosac`タグ付きの結合テストだけを自動スキップします。

外部バイナリなしの単体テストとLiveViewテストだけでも、ExUnitが314件、JSテストが11件あります。
検証コマンドは次のとおりです。

```sh
mix compile --warnings-as-errors
mix format --check-formatted
mix test
node --test test/js/prolog_completion_test.mjs
```

実バイナリまで含めて検証したい場合は、`MOSA_BIN_PATH`を渡して`mix test`を実行します。

## 1ステップ3ファイル以内で積み上げた現在地とこれから

`mosa_ide`の開発では、`ROADMAP.md`に沿って2つのルールを課しました。

1回のステップで触るファイルは最大3ファイル以内に収めること。
そして各ステップ完了時に、必ず警告ゼロコンパイルと全テスト通過を確認することです。

この制約のおかげで、各モジュールを小さく保ちながら段階的に積み上げられました。

Step 1のプロジェクト立ち上げから、Step 2の実行ブリッジ、Step 3のエディタ表示、Step 4のMVP結合へと順に形にしました。
続けてStep 5でテスト・デバッガ・ビルド・入力補完を載せています。

セキュリティ境界やマルチバイトUTF-8のエコー処理、選択点の再同期といった細かなバグも、ステップごとのレビューとテスト拡充で潰せました。

現時点でStep 5まで完了しており、今後は2つのフェーズを予定しています。

- **Step 6**（IDE体験の深化と保守基盤の強化）では、GitHub ActionsのCI導入と`EditorLive`のFunction Component分割を進めます。あわせてMonacoのホバー表示・定義ジャンプ・診断マーカー、`Cmd/Ctrl+Enter`即時実行、クエリ履歴、`.pl`ファイルの読み書きを追加する予定です。
- **Step 7**（ローカル向け`mix release`対応）では、`mix phx.server`を使わずに手元で動かせる自己完結型のリリース構成を整えます。

処理系本体に手を入れずとも、Elixirのプロセス管理とLiveView、Monaco Editorをうまく分担させれば実用的なローカルWeb IDEを作れます。

自作言語・CLIツールのフロントエンド設計を考えるときの参考になればうれしいです。

## 関連リポジトリ

- [mosa_ide](https://github.com/SilentMalachite/mosa_ide)（Web IDE本体）
- [Mosa Prolog](https://github.com/SilentMalachite/mosa-prolog)（Prolog処理系本体）
