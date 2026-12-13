defmodule MosaIdeWeb.EditorLive do
  @moduledoc """
  Mosa-Prolog Web IDE のメインエディタ画面（LiveView）。

  左ペインに Monaco Editor を用いたコードエディタ、右ペイン上部にクエリ入力欄、
  右ペイン下部に「出力結果 / テスト結果 / デバッガ / ビルド」の切り替えタブを配置する。
  文字入力はクライアント側で完結させ、クエリ実行・`mosatest` テスト実行・
  ステップデバッグ・`mosac` ネイティブビルドの操作時のみサーバーへイベントを通知する。
  """
  use MosaIdeWeb, :live_view

  require Logger

  alias MosaIde.{
    BuildArtifactStore,
    Builder,
    DebugSession,
    DiagnosticParser,
    ProcessHelper,
    QueryNormalizer,
    Session,
    TestRunner
  }

  alias MosaIdeWeb.EditorComponents

  # クエリ入力・コードサイズ・出力・トレース履歴の安全上限
  @max_query_length 4_096
  @max_query_bytes 65_536
  @max_code_bytes 262_144
  @max_outputs 100
  @max_trace_entries 200
  @max_debug_output_lines 200
  @editor_storage_key "mosa_ide:editor:main.pl"
  # 同じ consult 経路で main.pl を読み込む診断ソース（クエリ実行・デバッガ）
  @consult_family_sources [:consult, :debug]

  @debug_step_commands %{
    "creep" => :creep,
    "skip" => :skip,
    "leap" => :leap,
    "fail" => :fail,
    "retry" => :retry,
    "nodebug" => :nodebug,
    "abort" => :abort,
    "goals" => :goals,
    "write" => :write,
    "next_solution" => :next_solution,
    "accept_solution" => :accept_solution
  }

  # エディタ初期表示用のサンプルコード（親子・祖父母関係）
  @initial_code """
  % サンプル: 親子関係と祖父母の推論ルール
  parent(alice, bob).
  parent(bob, charlie).

  grandparent(X, Z) :-
      parent(X, Y),
      parent(Y, Z).
  """

  # ワンクリックで読み込める代表的な Prolog サンプルプリセット一覧
  @sample_presets [
    %{
      id: "family",
      label: "親子関係（基本）",
      query: "grandparent(alice, Who).",
      code: @initial_code
    },
    %{
      id: "lists",
      label: "リスト操作・再帰",
      query: "my_reverse([1, 2, 3, 4], Reversed).",
      code: """
      % サンプル: リスト操作と再帰（連結・反転・合計）
      my_append([], Ys, Ys).
      my_append([X | Xs], Ys, [X | Zs]) :-
          my_append(Xs, Ys, Zs).

      my_reverse(List, Reversed) :-
          my_reverse_acc(List, [], Reversed).

      my_reverse_acc([], Acc, Acc).
      my_reverse_acc([H | T], Acc, Reversed) :-
          my_reverse_acc(T, [H | Acc], Reversed).

      sum_list([], 0).
      sum_list([H | T], Sum) :-
          sum_list(T, Rest),
          Sum is H + Rest.
      """
    },
    %{
      id: "dcg",
      label: "DCG 文法解析",
      query: "phrase(sentence, [the, cat, chases, a, mouse]).",
      code: """
      % サンプル: DCG（確定節文法）による簡単な英文解析
      sentence --> noun_phrase, verb_phrase.

      noun_phrase --> determiner, noun.
      verb_phrase --> verb, noun_phrase.

      determiner --> [the].
      determiner --> [a].

      noun --> [cat].
      noun --> [mouse].
      noun --> [dog].

      verb --> [chases].
      verb --> [sees].
      """
    },
    %{
      id: "japanese",
      label: "日本語述語",
      query: "先祖(太郎, Who).",
      code: """
      % サンプル: 日本語述語と日本語アトムによる推論
      親(太郎, 花子).
      親(花子, 健太).
      親(健太, 美咲).

      先祖(X, Y) :-
          親(X, Y).
      先祖(X, Z) :-
          親(X, Y),
          先祖(Y, Z).
      """
    },
    %{
      id: "unit_test",
      label: "test/3 単体テスト",
      query: "factorial(5, Result).",
      code: """
      % サンプル: mosatest 向けの test/3 単体テスト
      factorial(0, 1) :- !.
      factorial(N, Result) :-
          N > 0,
          N1 is N - 1,
          factorial(N1, Sub),
          Result is N * Sub.

      test(factorial_base, factorial(0, 1), true).
      test(factorial_five, factorial(5, R), solutions([R = 120])).
      test(factorial_negative_fails, factorial(-1, _), fail).
      """
    }
  ]

  @doc false
  def sample_presets, do: @sample_presets

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "エディタ")
      |> assign(:initial_code, @initial_code)
      |> assign(:code, @initial_code)
      |> assign(:sample_presets, @sample_presets)
      |> assign(:selected_preset, "family")
      |> assign(:query_form, to_form(%{"expression" => "grandparent(alice, Who)."}, as: :query))
      |> assign(:has_outputs?, false)
      |> assign(:next_output_id, 1)
      |> assign(:status, :idle)
      |> assign(:session_pid, nil)
      |> assign(:session_ref, nil)
      |> assign(:session_error, nil)
      |> assign(:running_query, nil)
      |> assign(:run_seq, 0)
      |> assign(:active_tab, :output)
      |> assign(:test_form, to_form(%{}, as: :test_run))
      |> assign(:test_status, :idle)
      |> assign(:test_result, nil)
      |> assign(:test_error, nil)
      |> assign(:test_run_seq, 0)
      |> assign(:debug_form, to_form(%{"expression" => "grandparent(alice, Who)."}, as: :debug))
      |> assign(:debug_session_pid, nil)
      |> assign(:debug_session_ref, nil)
      |> assign(:debug_phase, :idle)
      |> assign(:debug_busy?, false)
      |> assign(:debug_query, nil)
      |> assign(:debug_entries, [])
      |> assign(:debug_total_steps, 0)
      |> assign(:debug_goal_stack, [])
      |> assign(:debug_output_lines, [])
      |> assign(:debug_error, nil)
      |> assign(:debug_run_seq, 0)
      |> assign(
        :build_form,
        to_form(
          %{
            "output_name" => "main",
            "interactive" => "false",
            "debug" => "false",
            "verbose" => "false"
          },
          as: :build
        )
      )
      |> assign(:build_status, :idle)
      |> assign(:build_result, nil)
      |> assign(:build_error, nil)
      |> assign(:build_run_seq, 0)
      |> assign(:pending_build_artifact_token, nil)
      |> assign(:diagnostics, [])
      |> assign(:invalidated_runs, %{})
      |> stream(:outputs, [], dom_id: &"output-entry-#{&1.id}")

    # 静的レンダリング（connected? == false）では外部プロセスを起動せず、WebSocket 接続後のみセッションを開始する
    socket =
      if connected?(socket) do
        start_session(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def terminate(_reason, socket) do
    _ = cancel_async(socket, :run_execution)
    _ = cancel_async(socket, :run_tests)
    _ = cancel_async(socket, :run_debug)
    _ = cancel_async(socket, :run_build)
    _ = BuildArtifactStore.delete_by_owner(self())

    if is_pid(socket.assigns[:session_pid]) do
      Session.stop(socket.assigns.session_pid)
    end

    if is_pid(socket.assigns[:debug_session_pid]) do
      DebugSession.stop(socket.assigns.debug_session_pid)
    end

    :ok
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-dvh lg:h-dvh flex flex-col lg:overflow-hidden bg-base-200 text-base-content">
      <EditorComponents.ide_header status={@status} />

      <main class="flex flex-1 min-h-0 flex-col p-4">
        <div
          :if={@session_error}
          id="session-error-banner"
          role="alert"
          class="alert alert-error mb-3 text-sm"
        >
          <span>{@session_error}</span>
        </div>

        <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
          <h1 class="text-lg font-semibold">
            Mosa-Prolog ワークスペース
          </h1>
          <p class="text-sm text-base-content/70">
            左ペインでルールを記述し、右ペインでクエリを実行できます。
          </p>
        </div>

        <div class="grid flex-1 min-h-0 grid-cols-1 gap-4 lg:grid-cols-12">
          <%!-- 左ペイン: コードエディタ --%>
          <section
            aria-labelledby="editor-pane-heading"
            class="flex min-h-[420px] flex-col overflow-hidden rounded-box border border-base-300 bg-base-100 shadow-sm lg:col-span-7 lg:min-h-0"
          >
            <div class="flex shrink-0 flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-2.5">
              <div class="flex items-center gap-2">
                <h2 id="editor-pane-heading" class="text-sm font-semibold">
                  コードエディタ（main.pl）
                </h2>
                <span class="text-xs text-base-content/60">
                  ローカル編集モード
                </span>
              </div>

              <div
                id="editor-file-toolbar"
                role="toolbar"
                aria-label="ファイル操作とサンプル切替"
                class="flex flex-wrap items-center gap-2"
              >
                <form
                  id="preset-form"
                  phx-submit="load_preset"
                  class="flex items-center gap-1.5"
                >
                  <input type="hidden" name="load_seq" value="" />
                  <label for="sample-preset-select" class="sr-only">
                    サンプルプリセット
                  </label>
                  <select
                    id="sample-preset-select"
                    name="preset"
                    aria-label="サンプルプリセット"
                    class="select select-bordered select-xs max-w-44"
                  >
                    <option
                      :for={preset <- @sample_presets}
                      value={preset.id}
                      selected={@selected_preset == preset.id}
                    >
                      {preset.label}
                    </option>
                  </select>
                  <button
                    type="submit"
                    id="load-preset-button"
                    class="btn btn-ghost btn-xs border border-base-300"
                  >
                    サンプル読込
                  </button>
                </form>

                <input
                  type="file"
                  id="pl-file-input"
                  accept=".pl,.pro,text/plain"
                  class="sr-only"
                  tabindex="-1"
                  aria-hidden="true"
                />
                <button
                  type="button"
                  id="open-pl-file-button"
                  class="btn btn-outline btn-xs"
                >
                  .pl を開く
                </button>
                <button
                  type="button"
                  id="download-pl-file-button"
                  class="btn btn-outline btn-xs"
                >
                  保存 (.pl)
                </button>
              </div>
            </div>

            <div
              id="editor-file-status"
              phx-update="ignore"
              hidden
              role="status"
              aria-live="polite"
              class="flex shrink-0 items-center justify-between gap-2 border-b border-base-300 bg-base-200/70 px-4 py-1.5 text-xs"
            >
              <span id="editor-file-status-text"></span>
              <button
                type="button"
                id="dismiss-file-status-button"
                aria-label="通知を閉じる"
                class="btn btn-ghost btn-xs"
              >
                ×
              </button>
            </div>

            <EditorComponents.diagnostics_bar diagnostics={@diagnostics} />

            <%!-- Monaco Editor が行数に応じて height を書き換えるため、外側でスクロールを吸収する --%>
            <div
              id="prolog-editor-container"
              phx-hook=".PrologEditorPersistence"
              data-storage-key={editor_storage_key()}
              data-completions-url={~p"/editor/completions"}
              data-editor-language="mosa-prolog"
              data-max-code-bytes={max_code_bytes()}
              class="flex-1 min-h-0 overflow-y-auto bg-[#282c34]"
            >
              <LiveMonacoEditor.code_editor
                path="main.pl"
                value={@initial_code}
                style="min-height: 360px; width: 100%;"
                opts={editor_opts()}
                data-testid="prolog-code-editor"
              />
            </div>
          </section>

          <%!-- 右ペイン: クエリ入力と実行結果出力 --%>
          <div class="flex min-h-[420px] flex-col gap-4 lg:col-span-5 lg:min-h-0">
            <section
              aria-labelledby="query-pane-heading"
              class="shrink-0 rounded-box border border-base-300 bg-base-100 p-4 shadow-sm"
            >
              <h2 id="query-pane-heading" class="mb-3 text-sm font-semibold">
                クエリ実行
              </h2>

              <.form
                for={@query_form}
                id="query-form"
                phx-submit="run_query"
                class="space-y-3"
              >
                <input
                  type="hidden"
                  id="prolog-code"
                  name={@query_form[:code].name}
                  value={@initial_code}
                  phx-update="ignore"
                />

                <div>
                  <label for="prolog-query" class="label mb-1 block text-sm font-medium">
                    Prolog クエリ
                  </label>
                  <input
                    type="text"
                    id="prolog-query"
                    name={@query_form[:expression].name}
                    value={@query_form[:expression].value}
                    autocomplete="off"
                    autocorrect="off"
                    autocapitalize="none"
                    spellcheck="false"
                    enterkeyhint="send"
                    maxlength={max_query_length()}
                    aria-describedby="prolog-query-hint"
                    placeholder="例: grandparent(alice, Who)."
                    class="input input-bordered w-full font-mono text-base"
                  />
                  <p id="prolog-query-hint" class="mt-1.5 text-xs text-base-content/70">
                    末尾にピリオド「.」を付けて入力してください（Cmd/Ctrl+Enter で実行、↑/↓ で履歴）。
                  </p>
                </div>

                <div class="flex flex-wrap items-center gap-2 pt-1">
                  <button
                    type="submit"
                    id="run-query-button"
                    disabled={@status == :running}
                    aria-busy={to_string(@status == :running)}
                    class="btn btn-primary min-h-11"
                  >
                    {if @status == :running, do: "実行中...", else: "実行"}
                  </button>
                  <button
                    type="button"
                    id="reset-session-button"
                    phx-click="reset_session"
                    class="btn btn-outline btn-warning min-h-11"
                  >
                    停止 / リセット
                  </button>
                </div>
              </.form>

              <.form
                for={@debug_form}
                id="debug-start-form"
                phx-submit="start_debug"
                class="mt-2 flex flex-wrap items-center gap-2"
              >
                <input
                  type="hidden"
                  id="debug-code"
                  name={@debug_form[:code].name}
                  value={@initial_code}
                  phx-update="ignore"
                />
                <input
                  type="hidden"
                  id="debug-expression"
                  name={@debug_form[:expression].name}
                  value={@query_form[:expression].value}
                />
                <button
                  type="submit"
                  id="start-debug-button"
                  disabled={@debug_busy?}
                  aria-busy={to_string(@debug_busy?)}
                  class="btn btn-accent btn-outline min-h-11"
                >
                  {if @debug_busy?, do: "デバッグ処理中...", else: "ステップデバッグ開始"}
                </button>
              </.form>
            </section>

            <section
              aria-labelledby="results-pane-heading"
              class="flex flex-1 min-h-0 flex-col rounded-box border border-base-300 bg-base-100 shadow-sm"
            >
              <h2 id="results-pane-heading" class="sr-only">出力結果・テスト結果・デバッガ・ビルド</h2>

              <EditorComponents.results_tab_bar
                active_tab={@active_tab}
                test_form={@test_form}
                initial_code={@initial_code}
                test_status={@test_status}
                test_result={@test_result}
                debug_phase={@debug_phase}
                debug_busy?={@debug_busy?}
                build_status={@build_status}
                build_result={@build_result}
                build_error={@build_error}
                tablist_hook={"#{inspect(__MODULE__)}.ResultsTabList"}
              />

              <EditorComponents.output_panel
                active_tab={@active_tab}
                status={@status}
                has_outputs?={@has_outputs?}
                outputs_stream={@streams.outputs}
                panel_hook={"#{inspect(__MODULE__)}.OutputAutoScroll"}
              />

              <EditorComponents.test_panel
                active_tab={@active_tab}
                test_status={@test_status}
                test_result={@test_result}
                test_error={@test_error}
              />

              <EditorComponents.debugger_panel
                active_tab={@active_tab}
                debug_phase={@debug_phase}
                debug_busy?={@debug_busy?}
                debug_query={@debug_query}
                debug_entries={@debug_entries}
                debug_total_steps={@debug_total_steps}
                debug_goal_stack={@debug_goal_stack}
                debug_output_lines={@debug_output_lines}
                debug_error={@debug_error}
                max_trace_entries={max_trace_entries()}
                panel_hook={"#{inspect(__MODULE__)}.DebugAutoScroll"}
              />

              <EditorComponents.build_panel
                active_tab={@active_tab}
                build_form={@build_form}
                initial_code={@initial_code}
                build_status={@build_status}
                build_result={@build_result}
                build_error={@build_error}
              />
            </section>
          </div>
        </div>
      </main>

      <Layouts.flash_group flash={@flash} />

      <script :type={Phoenix.LiveView.ColocatedHook} name=".PrologEditorPersistence">
        // 再マウント前の応答と区別するため、要求番号はフックを作り直しても引き継ぐ。
        let clearSeq = 0

        // 再接続で Monaco Editor が再生成されても編集中のコードを失わないよう sessionStorage へ退避・復元する
        // 文字入力ごとにサーバーへ送信せず、実行時のみ隠しフィールドへ同期し、ローカル .pl 入出力とプリセット反映も担う
        export default {
          mounted() {
            this.storageKey = this.el.dataset.storageKey || "mosa_ide:editor:main.pl"
            this.maxCodeBytes = Number.parseInt(this.el.dataset.maxCodeBytes || "262144", 10) || 262144
            this.editor = null
            this.loadSeq = 0
            this.submittedSinceEdit = false
            this.saveTimer = null
            this.contentDisposable = null

            // 保存待ちに Monaco のモデルが破棄されても復元できるよう、最新の本文を保持する。
            try {
              this.currentCode = window.sessionStorage.getItem(this.storageKey)
            } catch (_error) {
              this.currentCode = null
            }

            this.syncCodeInput = () => {
              if (this.currentCode === null) return

              for (const inputId of ["prolog-code", "test-code", "debug-code", "build-code"]) {
                const codeInput = document.getElementById(inputId)
                if (codeInput) {
                  codeInput.value = this.currentCode
                }
              }
            }

            this.syncDebugExpression = () => {
              const queryInput = document.getElementById("prolog-query")
              const debugExprInput = document.getElementById("debug-expression")
              if (queryInput && debugExprInput) {
                debugExprInput.value = queryInput.value
              }
            }

            this.saveNow = () => {
              if (this.currentCode === null) return
              try {
                window.sessionStorage.setItem(this.storageKey, this.currentCode)
              } catch (_error) {
                // プライベートブラウジング等で sessionStorage が使えない環境は無視する
              }
            }

            this.scheduleSave = () => {
              if (this.saveTimer) window.clearTimeout(this.saveTimer)
              this.saveTimer = window.setTimeout(() => {
                this.saveTimer = null
                this.saveNow()
              }, 200)
            }

            this.showFileStatus = (message, isError = false) => {
              const bar = document.getElementById("editor-file-status")
              const textEl = document.getElementById("editor-file-status-text")
              if (!bar || !textEl) return

              textEl.textContent = message
              bar.setAttribute("role", isError ? "alert" : "status")
              bar.classList.toggle("text-error", isError)
              bar.classList.toggle("bg-error/10", isError)
              bar.classList.toggle("text-base-content", !isError)
              bar.classList.toggle("bg-base-200/70", !isError)
              bar.hidden = false
            }

            this.hideFileStatus = () => {
              const bar = document.getElementById("editor-file-status")
              const textEl = document.getElementById("editor-file-status-text")
              if (!bar) return
              if (textEl) textEl.textContent = ""
              bar.hidden = true
            }

            // 最初の編集やファイル読込で診断クリアを要求する。サーバーが受理するまでの間に届く
            // 古い診断を破棄できるよう、先に言語機能側へ要求開始を通知する。
            this.requestDiagnosticsClear = async () => {
              const detail = { clear_seq: ++clearSeq }
              window.dispatchEvent(new CustomEvent("mosa:diagnostics-clear-requested", { detail }))
              try {
                await this.pushEvent("clear_editor_diagnostics", detail)
              } catch (_error) {
                // 切断中の送信失敗で診断の反映や次のクリア要求を止めない。
                if (detail.clear_seq === clearSeq) {
                  const diagBar = document.getElementById("editor-diagnostics-bar")
                  if (diagBar) delete diagBar.dataset.clearing
                }
                window.dispatchEvent(new CustomEvent("mosa:diagnostics-clear-failed", { detail }))
              }
            }

            // 実行直後は診断バーがなくても、最初の編集で処理中の診断を無効化する。
            this.invalidateDiagnosticsOnEdit = () => {
              const diagBar = document.getElementById("editor-diagnostics-bar")
              if (!this.submittedSinceEdit && (!diagBar || diagBar.dataset.clearing === "true")) return
              this.submittedSinceEdit = false
              if (diagBar) diagBar.dataset.clearing = "true"
              this.requestDiagnosticsClear()
            }

            this.applyLoadedCode = (nextCode) => {
              if (typeof nextCode !== "string") return
              this.loadSeq += 1
              this.submittedSinceEdit = false

              if (this.saveTimer) {
                window.clearTimeout(this.saveTimer)
                this.saveTimer = null
              }

              this.currentCode = nextCode
              if (this.editor && this.editor.getModel?.() !== null && this.editor.getValue() !== nextCode) {
                this.editor.setValue(nextCode)
              }
              this.saveNow()
              this.syncCodeInput()
            }

            this.handleFileSelected = async (file) => {
              if (!file) return
              const readSeq = ++this.loadSeq

              const fileName = file.name || "unknown"
              const lowerName = fileName.toLowerCase()
              if (!lowerName.endsWith(".pl") && !lowerName.endsWith(".pro")) {
                this.showFileStatus(
                  "拡張子が .pl または .pro のファイルを選択してください。",
                  true
                )
                return
              }

              if (file.size > this.maxCodeBytes) {
                this.showFileStatus(
                  "ファイルサイズが上限（256 KiB）を超えています。",
                  true
                )
                return
              }

              let buffer
              try {
                buffer = await file.arrayBuffer()
              } catch (_error) {
                if (readSeq !== this.loadSeq) return
                this.showFileStatus("ファイルの読み込みに失敗しました。", true)
                return
              }
              if (readSeq !== this.loadSeq) return

              if (buffer.byteLength > this.maxCodeBytes) {
                this.showFileStatus(
                  "ファイルサイズが上限（256 KiB）を超えています。",
                  true
                )
                return
              }

              let decoded
              try {
                decoded = new TextDecoder("utf-8", { fatal: true }).decode(buffer)
              } catch (_error) {
                this.showFileStatus(
                  "UTF-8 として解釈できないファイルのため読み込みを中止しました。",
                  true
                )
                return
              }

              // UTF-8 BOM がある場合は先頭から取り除く
              if (decoded.startsWith("\uFEFF")) {
                decoded = decoded.slice(1)
              }

              if (decoded.includes("\0")) {
                this.showFileStatus(
                  "ファイルに利用できない制御文字（NUL バイト）が含まれています。",
                  true
                )
                return
              }

              this.applyLoadedCode(decoded)
              window.dispatchEvent(
                new CustomEvent("phx:prolog:diagnostics", { detail: { markers: [] } })
              )
              this.requestDiagnosticsClear()
              this.showFileStatus(`${fileName} を読み込みました。`, false)
            }

            this.downloadCurrentCode = () => {
              let code = this.currentCode
              if (code === null) {
                const codeInput = document.getElementById("prolog-code")
                code = codeInput ? codeInput.value : ""
              }

              const blob = new Blob([code], { type: "text/plain;charset=utf-8" })
              const url = URL.createObjectURL(blob)
              const link = document.createElement("a")
              link.href = url
              link.download = "main.pl"
              document.body.appendChild(link)
              link.click()
              link.remove()
              window.setTimeout(() => URL.revokeObjectURL(url), 1000)
              this.showFileStatus("main.pl を保存しました。", false)
            }

            this.onDocumentClick = (ev) => {
              const rawTarget = ev.target
              const target =
                rawTarget && typeof rawTarget.closest === "function"
                  ? rawTarget
                  : rawTarget &&
                      rawTarget.parentElement &&
                      typeof rawTarget.parentElement.closest === "function"
                    ? rawTarget.parentElement
                    : null
              if (!target) return

              if (target.closest("#open-pl-file-button")) {
                const fileInput = document.getElementById("pl-file-input")
                if (fileInput) fileInput.click()
                return
              }
              if (target.closest("#download-pl-file-button")) {
                this.downloadCurrentCode()
                return
              }
              if (target.closest("#dismiss-file-status-button")) {
                this.hideFileStatus()
              }
            }

            this.onDocumentChange = (ev) => {
              if (!ev.target || ev.target.id !== "pl-file-input") return
              const file = ev.target.files && ev.target.files[0]
              ev.target.value = ""
              if (file) {
                this.handleFileSelected(file)
              }
            }

            // LiveView の submit ハンドラより先に発火させて隠しフィールドへ最新コードを入れる
            this.onDocumentSubmit = (ev) => {
              const id = ev.target && ev.target.id
              if (id === "preset-form") {
                ev.target.elements.load_seq.value = String(++this.loadSeq)
                this.queryAtRequest = document.getElementById("prolog-query")?.value
                return
              }
              if (
                id === "query-form" ||
                id === "test-runner-form" ||
                id === "debug-start-form" ||
                id === "build-form"
              ) {
                this.submittedSinceEdit = true
                this.saveNow()
                this.syncCodeInput()
                if (id === "debug-start-form") {
                  this.syncDebugExpression()
                }
              }
            }

            this.onEditorMounted = (ev) => {
              const editor = ev.detail && ev.detail.editor && ev.detail.editor.standalone_code_editor
              if (!editor) return

              if (this.contentDisposable) {
                this.contentDisposable.dispose()
                this.contentDisposable = null
              }
              if (this.saveTimer) {
                window.clearTimeout(this.saveTimer)
                this.saveTimer = null
                this.saveNow()
              }

              this.editor = editor
              if (this.currentCode === null) {
                this.currentCode = editor.getValue()
              } else if (this.currentCode !== editor.getValue()) {
                editor.setValue(this.currentCode)
              }

              this.syncCodeInput()

              this.contentDisposable = editor.onDidChangeModelContent(() => {
                if (editor.getModel?.() === null) return
                const code = editor.getValue()
                if (code === this.currentCode) return
                this.currentCode = code
                this.loadSeq += 1
                this.scheduleSave()
                this.invalidateDiagnosticsOnEdit()
              })
            }

            this.handleEvent("prolog:load_preset", (payload) => {
              // 送信後の編集・ファイル選択・別のサンプル読込を優先する。
              if (payload?.load_seq !== String(this.loadSeq) || typeof payload.code !== "string") return
              // 応答待ちに旧本文で開始された処理の診断も無効化する。
              const submitted = this.submittedSinceEdit
              this.applyLoadedCode(payload.code)
              if (submitted) this.requestDiagnosticsClear()
              if (typeof payload.query === "string") {
                const queryInput = document.getElementById("prolog-query")
                if (queryInput && queryInput.value === this.queryAtRequest) {
                  queryInput.value = payload.query
                  queryInput.dispatchEvent(new Event("input", { bubbles: true }))
                }
                this.syncDebugExpression()
              }
              if (typeof payload.label === "string" && payload.label.length > 0) {
                this.showFileStatus(`サンプル「${payload.label}」を読み込みました。`, false)
              }
            })

            this.syncCodeInput()
            this.syncDebugExpression()
            this.el.addEventListener("lme:editor_mounted", this.onEditorMounted)
            document.addEventListener("submit", this.onDocumentSubmit, true)
            document.addEventListener("click", this.onDocumentClick)
            document.addEventListener("change", this.onDocumentChange)
            window.addEventListener("pagehide", this.saveNow)
          },

          destroyed() {
            this.loadSeq += 1
            this.saveNow()
            this.el.removeEventListener("lme:editor_mounted", this.onEditorMounted)
            document.removeEventListener("submit", this.onDocumentSubmit, true)
            document.removeEventListener("click", this.onDocumentClick)
            document.removeEventListener("change", this.onDocumentChange)
            window.removeEventListener("pagehide", this.saveNow)
            if (this.saveTimer) {
              window.clearTimeout(this.saveTimer)
              this.saveTimer = null
            }
            if (this.contentDisposable) {
              this.contentDisposable.dispose()
              this.contentDisposable = null
            }
            this.editor = null
            this.currentCode = null
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".OutputAutoScroll">
        // Stream で新しい出力が追加された際や出力タブへ復帰した際に出力パネルを最下部へ自動スクロールする
        export default {
          mounted() {
            this.scrollRaf = null

            this.scrollToBottom = () => {
              this.el.scrollTop = this.el.scrollHeight
            }

            this.scheduleScrollToBottom = () => {
              if (this.scrollRaf) window.cancelAnimationFrame(this.scrollRaf)
              this.scrollRaf = window.requestAnimationFrame(() => {
                this.scrollRaf = null
                this.scrollToBottom()
              })
            }

            const list = this.el.querySelector("#output-list")
            if (list) {
              this.observer = new MutationObserver((mutations) => {
                const hasAddedNodes = mutations.some((mutation) => mutation.addedNodes.length > 0)
                if (hasAddedNodes) {
                  this.scheduleScrollToBottom()
                }
              })
              this.observer.observe(list, { childList: true })
            }

            const tabpanel = this.el.closest('[role="tabpanel"]')
            if (tabpanel) {
              this.visibilityObserver = new MutationObserver(() => {
                if (!tabpanel.hidden && !tabpanel.classList.contains("hidden")) {
                  this.scheduleScrollToBottom()
                }
              })
              this.visibilityObserver.observe(tabpanel, {
                attributes: true,
                attributeFilter: ["hidden", "class"]
              })
            }

            this.scrollToBottom()
          },

          destroyed() {
            if (this.scrollRaf) {
              window.cancelAnimationFrame(this.scrollRaf)
              this.scrollRaf = null
            }
            if (this.observer) {
              this.observer.disconnect()
              this.observer = null
            }
            if (this.visibilityObserver) {
              this.visibilityObserver.disconnect()
              this.visibilityObserver = null
            }
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".DebugAutoScroll">
        // トレース履歴の追記やデバッガタブ復帰時に現在停止行または最下部へ自動スクロールする
        export default {
          mounted() {
            this.scrollRaf = null

            this.scrollToLatest = () => {
              if (this.el.hidden || this.el.classList.contains("hidden")) return
              const current = this.el.querySelector('[data-current="true"]')
              if (current && typeof current.scrollIntoView === "function") {
                current.scrollIntoView({ block: "nearest" })
              } else {
                this.el.scrollTop = this.el.scrollHeight
              }
            }

            this.scheduleScroll = () => {
              if (this.scrollRaf) window.cancelAnimationFrame(this.scrollRaf)
              this.scrollRaf = window.requestAnimationFrame(() => {
                this.scrollRaf = null
                this.scrollToLatest()
              })
            }

            this.observer = new MutationObserver((mutations) => {
              const hasRelevantChange = mutations.some(
                (mutation) =>
                  mutation.addedNodes.length > 0 ||
                  mutation.attributeName === "data-current" ||
                  mutation.attributeName === "hidden" ||
                  mutation.attributeName === "class"
              )
              if (hasRelevantChange) {
                this.scheduleScroll()
              }
            })

            this.observer.observe(this.el, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ["data-current", "hidden", "class"]
            })
          },

          destroyed() {
            if (this.scrollRaf) {
              window.cancelAnimationFrame(this.scrollRaf)
              this.scrollRaf = null
            }
            if (this.observer) {
              this.observer.disconnect()
              this.observer = null
            }
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ResultsTabList">
        // WAI-ARIA Tabs パターンに従い、左右矢印・Home・End キーでタブ間のフォーカスと選択を切り替える
        export default {
          mounted() {
            this.onKeyDown = (ev) => {
              if (ev.altKey || ev.ctrlKey || ev.metaKey || ev.shiftKey) return

              const tabs = Array.from(this.el.querySelectorAll('[role="tab"]'))
              if (tabs.length === 0) return

              const currentIndex = tabs.indexOf(document.activeElement)
              if (currentIndex === -1) return

              let nextIndex = null
              if (ev.key === "ArrowRight") {
                nextIndex = (currentIndex + 1) % tabs.length
              } else if (ev.key === "ArrowLeft") {
                nextIndex = (currentIndex - 1 + tabs.length) % tabs.length
              } else if (ev.key === "Home") {
                nextIndex = 0
              } else if (ev.key === "End") {
                nextIndex = tabs.length - 1
              }

              if (nextIndex !== null) {
                ev.preventDefault()
                if (nextIndex !== currentIndex) {
                  const nextTab = tabs[nextIndex]
                  nextTab.focus()
                  nextTab.click()
                }
              }
            }

            this.el.addEventListener("keydown", this.onKeyDown)
          },

          destroyed() {
            this.el.removeEventListener("keydown", this.onKeyDown)
          }
        }
      </script>
    </div>
    """
  end

  @impl true
  def handle_event("run_query", %{"query" => query_params}, socket) when is_map(query_params) do
    socket = assign(socket, :active_tab, :output)

    with {:ok, expression, code} <- extract_run_params(query_params, socket.assigns.code),
         :ok <- validate_query_length(expression),
         :ok <- validate_code_size(code) do
      handle_validated_run_query(expression, code, socket)
    else
      {:error, :invalid_payload} ->
        {:noreply,
         append_output(socket, %{
           kind: :error,
           query: "",
           body: "不正なクエリ入力を受信しました。"
         })}

      {:error, message} ->
        {:noreply,
         append_output(socket, %{
           kind: :error,
           query: "",
           body: message
         })}
    end
  end

  # 不正・欠損ペイロードで LiveView がクラッシュし、未保存の編集内容が失われるのを防ぐ
  def handle_event("run_query", _params, socket) do
    {:noreply,
     socket
     |> assign(:active_tab, :output)
     |> append_output(%{
       kind: :error,
       query: "",
       body: "不正なクエリ入力を受信しました。"
     })}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => "output"}, socket) do
    {:noreply, assign(socket, :active_tab, :output)}
  end

  def handle_event("switch_tab", %{"tab" => "tests"}, socket) do
    {:noreply, assign(socket, :active_tab, :tests)}
  end

  def handle_event("switch_tab", %{"tab" => "debug"}, socket) do
    {:noreply, assign(socket, :active_tab, :debug)}
  end

  def handle_event("switch_tab", %{"tab" => "build"}, socket) do
    {:noreply, assign(socket, :active_tab, :build)}
  end

  def handle_event("switch_tab", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("run_tests", %{"test_run" => test_params}, socket) when is_map(test_params) do
    with {:ok, code} <- extract_test_code(test_params, socket.assigns.code),
         :ok <- validate_code_size(code) do
      handle_validated_run_tests(code, socket)
    else
      {:error, :invalid_payload} ->
        {:noreply, assign_test_validation_error(socket, "不正なテスト実行リクエストを受信しました。")}

      {:error, message} ->
        {:noreply, assign_test_validation_error(socket, message)}
    end
  end

  def handle_event("run_tests", _params, socket) do
    {:noreply, assign_test_validation_error(socket, "不正なテスト実行リクエストを受信しました。")}
  end

  def handle_event("cancel_tests", _params, socket) do
    if socket.assigns.test_status == :running do
      {:noreply,
       socket
       |> cancel_async(:run_tests)
       |> update(:test_run_seq, &(&1 + 1))
       |> assign(:test_status, :idle)
       |> assign(:test_result, nil)
       |> assign(:test_error, "テストの実行を中断しました。")
       |> clear_diagnostics_for_source(:test)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("clear_test_results", _params, socket) do
    next_status = if socket.assigns.test_status == :running, do: :running, else: :idle

    {:noreply,
     socket
     |> assign(:test_status, next_status)
     |> assign(:test_result, nil)
     |> assign(:test_error, nil)
     |> clear_diagnostics_for_source(:test)}
  end

  def handle_event("clear_output", _params, socket) do
    {:noreply,
     socket
     |> stream(:outputs, [], reset: true)
     |> assign(:has_outputs?, false)
     |> clear_diagnostics_for_source(:consult)}
  end

  def handle_event("reveal_diagnostic_line", params, socket) when is_map(params) do
    case parse_reveal_position(params) do
      {:ok, line, column} ->
        {:noreply, push_event(socket, "prolog:reveal_line", %{line: line, column: column})}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("reveal_diagnostic_line", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("load_preset", %{"preset" => preset_id, "load_seq" => seq}, socket)
      when is_binary(preset_id) and is_binary(seq) and byte_size(seq) in 1..16 do
    case find_sample_preset(preset_id) do
      nil ->
        {:noreply, socket}

      preset ->
        # 本文とクエリは Hook が要求番号を照合してから反映する。
        socket =
          socket
          |> assign(:selected_preset, preset.id)
          |> invalidate_running_diagnostics()
          |> clear_all_diagnostics()
          |> push_event("prolog:load_preset", %{
            load_seq: seq,
            id: preset.id,
            label: preset.label,
            code: preset.code,
            query: preset.query
          })

        {:noreply, socket}
    end
  end

  def handle_event("load_preset", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("clear_editor_diagnostics", params, socket) do
    socket = invalidate_running_diagnostics(socket)

    socket =
      if socket.assigns.diagnostics != [] do
        clear_all_diagnostics(socket)
      else
        socket
      end

    # 診断が空でも、クライアントが最新の要求の完了を判定できるように応答する。
    ack =
      case params do
        %{"clear_seq" => seq} when is_integer(seq) and seq > 0 -> %{clear_seq: seq}
        _ -> %{}
      end

    {:noreply, push_event(socket, "prolog:diagnostics_cleared", ack)}
  end

  def handle_event("start_debug", %{"debug" => debug_params}, socket) when is_map(debug_params) do
    socket = assign(socket, :active_tab, :debug)

    with {:ok, expression, code} <- extract_run_params(debug_params, socket.assigns.code),
         :ok <- validate_query_length(expression),
         :ok <- validate_code_size(code) do
      handle_validated_start_debug(expression, code, socket)
    else
      {:error, :invalid_payload} ->
        {:noreply, assign_debug_validation_error(socket, "不正なデバッグ開始リクエストを受信しました。")}

      {:error, message} ->
        {:noreply, assign_debug_validation_error(socket, message)}
    end
  end

  def handle_event("start_debug", _params, socket) do
    {:noreply,
     socket
     |> assign(:active_tab, :debug)
     |> assign_debug_validation_error("不正なデバッグ開始リクエストを受信しました。")}
  end

  def handle_event("debug_step", %{"command" => cmd_str}, socket) when is_binary(cmd_str) do
    case Map.fetch(@debug_step_commands, cmd_str) do
      {:ok, command} ->
        handle_validated_debug_step(command, socket)

      :error ->
        {:noreply, assign(socket, :debug_error, "不正なデバッグコマンドを受信しました。")}
    end
  end

  def handle_event("debug_step", _params, socket) do
    {:noreply, assign(socket, :debug_error, "不正なデバッグコマンドを受信しました。")}
  end

  def handle_event("clear_debug", _params, socket) do
    # 実行中・一時停止中・選択点待機中は現在停止中のコンテキスト消失を防ぐためクリアを抑止する
    if socket.assigns.debug_busy? or socket.assigns.debug_phase in [:paused, :awaiting_choice] do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:debug_phase, :idle)
       |> assign(:debug_query, nil)
       |> assign(:debug_entries, [])
       |> assign(:debug_total_steps, 0)
       |> assign(:debug_goal_stack, [])
       |> assign(:debug_output_lines, [])
       |> assign(:debug_error, nil)
       |> clear_diagnostics_for_source(:debug)}
    end
  end

  def handle_event("run_build", %{"build" => build_params}, socket) when is_map(build_params) do
    case extract_build_params(build_params, socket.assigns.code) do
      {:ok, code, raw_output_name, opts_map} ->
        socket = maybe_preserve_build_form(socket, raw_output_name, opts_map)

        with :ok <- validate_code_size(code),
             {:ok, output_name} <- validate_build_output_name(raw_output_name) do
          handle_validated_run_build(code, output_name, opts_map, socket)
        else
          {:error, message} ->
            {:noreply, assign_build_validation_error(socket, message)}
        end

      {:error, :invalid_payload} ->
        {:noreply, assign_build_validation_error(socket, "不正なビルド実行リクエストを受信しました。")}
    end
  end

  def handle_event("run_build", _params, socket) do
    {:noreply, assign_build_validation_error(socket, "不正なビルド実行リクエストを受信しました。")}
  end

  def handle_event("cancel_build", _params, socket) do
    if socket.assigns.build_status == :running do
      _ = maybe_delete_artifact(socket.assigns.build_result)
      _ = maybe_delete_token(socket.assigns[:pending_build_artifact_token])

      {:noreply,
       socket
       |> cancel_async(:run_build)
       |> update(:build_run_seq, &(&1 + 1))
       |> assign(:build_status, :idle)
       |> assign(:build_result, nil)
       |> assign(:build_error, "ビルドの実行を中断しました。")
       |> assign(:pending_build_artifact_token, nil)
       |> clear_diagnostics_for_source(:build)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("clear_build", _params, socket) do
    if socket.assigns.build_status == :running do
      {:noreply, socket}
    else
      _ = maybe_delete_artifact(socket.assigns.build_result)
      _ = maybe_delete_token(socket.assigns[:pending_build_artifact_token])

      {:noreply,
       socket
       |> assign(:build_status, :idle)
       |> assign(:build_result, nil)
       |> assign(:build_error, nil)
       |> assign(:pending_build_artifact_token, nil)
       |> clear_diagnostics_for_source(:build)}
    end
  end

  @impl true
  def handle_event("reset_session", _params, socket) do
    was_running? =
      socket.assigns.status == :running or
        socket.assigns.test_status == :running or
        socket.assigns.debug_busy? or
        socket.assigns.build_status == :running

    was_test_running? = socket.assigns.test_status == :running
    was_build_running? = socket.assigns.build_status == :running

    socket =
      socket
      |> clear_flash()
      |> cancel_async(:run_execution)
      |> update(:run_seq, &(&1 + 1))
      |> maybe_cancel_running_tests(was_test_running?)
      |> maybe_cancel_running_build(was_build_running?)
      |> reset_debug_state()
      |> restart_or_reset_session()
      |> stream(:outputs, [], reset: true)
      |> assign(:has_outputs?, false)
      |> assign(:running_query, nil)
      |> clear_all_diagnostics()

    socket =
      if is_pid(socket.assigns.session_pid) do
        message =
          if was_running? do
            "実行を中断し、Mosa セッションをリセットしました。"
          else
            "Mosa セッションをリセットしました。"
          end

        put_flash(socket, :info, message)
      else
        put_flash(
          socket,
          :error,
          socket.assigns.session_error || "Mosa セッションの再起動に失敗しました。"
        )
      end

    {:noreply, socket}
  end

  # 未知のイベント名で LiveView がクラッシュし、編集中のコードが失われるのを防ぐ
  def handle_event(event, _params, socket) do
    Logger.warning("EditorLive で未知のイベントを受信しました: #{inspect(event)}")
    {:noreply, socket}
  end

  @impl true
  def handle_async(:run_execution, {:exit, {:shutdown, :cancel}}, socket) do
    {:noreply, socket}
  end

  def handle_async(
        :run_execution,
        {:ok, {seq, _result}},
        %{assigns: %{run_seq: current_seq}} = socket
      )
      when seq != current_seq do
    {:noreply, socket}
  end

  def handle_async(:run_execution, {:ok, {seq, result}}, %{assigns: %{run_seq: seq}} = socket) do
    query_label = socket.assigns.running_query || ""
    next_status = if is_pid(socket.assigns.session_pid), do: :idle, else: :error

    socket =
      case result do
        {:ok, consult_output, query_output} ->
          body =
            if consult_output == "" do
              query_output
            else
              "[読み込み出力]\n#{consult_output}\n\n#{query_output}"
            end

          # consult 成功時は同じ読み込み経路であるデバッガの読み込み診断も古くなるため差し替え、警告のみ表示する
          socket
          |> append_output(%{kind: :info, query: query_label, body: body})
          |> replace_diagnostics(
            @consult_family_sources,
            DiagnosticParser.parse_consult_warnings(consult_output),
            :run_seq
          )

        {:error, {:consult_failed, message} = reason} ->
          socket
          |> append_output(%{
            kind: :error,
            query: query_label,
            body: format_execution_error(reason)
          })
          |> replace_diagnostics(:consult, DiagnosticParser.parse_consult(message), :run_seq)

        {:error, reason} ->
          socket
          |> append_output(%{
            kind: :error,
            query: query_label,
            body: format_execution_error(reason)
          })
          |> clear_diagnostics_for_source(:consult, :run_seq)
      end

    {:noreply,
     socket
     |> assign(:status, next_status)
     |> assign(:running_query, nil)}
  end

  def handle_async(:run_execution, {:exit, reason}, socket) do
    if socket.assigns.status == :running do
      Logger.warning("EditorLive の非同期実行タスクが異常終了しました: #{inspect(reason)}")
      query_label = socket.assigns.running_query || ""
      next_status = if is_pid(socket.assigns.session_pid), do: :idle, else: :error

      {:noreply,
       socket
       |> append_output(%{
         kind: :error,
         query: query_label,
         body: "クエリの実行中に予期しないエラーが発生しました。"
       })
       |> assign(:status, next_status)
       |> assign(:running_query, nil)
       |> clear_diagnostics_for_source(:consult, :run_seq)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:run_tests, {:exit, {:shutdown, :cancel}}, socket) do
    {:noreply, socket}
  end

  def handle_async(
        :run_tests,
        {:ok, {seq, _result}},
        %{assigns: %{test_run_seq: current_seq}} = socket
      )
      when seq != current_seq do
    {:noreply, socket}
  end

  def handle_async(:run_tests, {:ok, {seq, result}}, %{assigns: %{test_run_seq: seq}} = socket) do
    socket =
      case result do
        {:ok, test_result} ->
          # LiveView のメモリ常駐量を抑えるため、UI 表示に必要なキーのみを assigns へ保持する
          ui_result =
            Map.take(test_result, [
              :status,
              :summary,
              :duration_ms,
              :failures,
              :failure_count,
              :stdout,
              :unmatched_stderr
            ])

          socket
          |> assign(:test_status, ui_result.status)
          |> assign(:test_result, ui_result)
          |> assign(:test_error, nil)
          |> replace_diagnostics(
            :test,
            DiagnosticParser.parse_test_result(test_result),
            :test_run_seq
          )

        {:error, reason} ->
          socket
          |> assign(:test_status, :error)
          |> assign(:test_result, nil)
          |> assign(:test_error, format_test_error(reason))
          |> clear_diagnostics_for_source(:test, :test_run_seq)
      end

    {:noreply, socket}
  end

  def handle_async(:run_tests, {:exit, reason}, socket) do
    if socket.assigns.test_status == :running do
      Logger.warning("EditorLive のテスト非同期実行タスクが異常終了しました: #{inspect(reason)}")

      {:noreply,
       socket
       |> assign(:test_status, :error)
       |> assign(:test_result, nil)
       |> assign(:test_error, "テストの実行中に予期しないエラーが発生しました。")
       |> clear_diagnostics_for_source(:test, :test_run_seq)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:run_debug, {:exit, {:shutdown, :cancel}}, socket) do
    {:noreply, socket}
  end

  def handle_async(
        :run_debug,
        {:ok, {seq, _op, _result}},
        %{assigns: %{debug_run_seq: current_seq}} = socket
      )
      when seq != current_seq do
    {:noreply, socket}
  end

  def handle_async(
        :run_debug,
        {:ok, {seq, op, {:ok, step_result}}},
        %{assigns: %{debug_run_seq: seq}} = socket
      ) do
    socket = apply_debug_step_result(socket, op, step_result)

    # デバッガの読み込み成功時は、同じ読み込み経路の診断（デバッガ・クエリ実行）だけを消去する
    socket =
      if op == :start,
        do: replace_diagnostics(socket, @consult_family_sources, [], :debug_run_seq),
        else: socket

    {:noreply, socket}
  end

  def handle_async(
        :run_debug,
        {:ok, {seq, _op, {:error, {:consult_failed, message} = reason}}},
        %{assigns: %{debug_run_seq: seq}} = socket
      ) do
    {:noreply,
     socket
     |> apply_debug_step_error(reason)
     |> replace_diagnostics(
       :debug,
       message |> DiagnosticParser.parse_consult() |> tag_diagnostics_source(:debug),
       :debug_run_seq
     )}
  end

  def handle_async(
        :run_debug,
        {:ok, {seq, op, {:error, reason}}},
        %{assigns: %{debug_run_seq: seq}} = socket
      ) do
    socket = apply_debug_step_error(socket, reason)

    socket =
      if op == :start,
        do: clear_diagnostics_for_source(socket, :debug, :debug_run_seq),
        else: socket

    {:noreply, socket}
  end

  def handle_async(:run_debug, {:exit, reason}, socket) do
    if socket.assigns.debug_busy? do
      Logger.warning("EditorLive のデバッグ非同期タスクが異常終了しました: #{inspect(reason)}")

      {:noreply,
       socket
       |> assign(:debug_busy?, false)
       |> assign(:debug_phase, :error)
       |> assign(:debug_error, "デバッグ処理中に予期しないエラーが発生しました。")
       |> clear_diagnostics_for_source(:debug, :debug_run_seq)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:run_build, {:exit, {:shutdown, :cancel}}, socket) do
    {:noreply, socket}
  end

  def handle_async(
        :run_build,
        {:ok, {seq, result}},
        %{assigns: %{build_run_seq: current_seq}} = socket
      )
      when seq != current_seq do
    cleanup_orphaned_build_result(result)
    {:noreply, socket}
  end

  def handle_async(:run_build, {:ok, {seq, result}}, %{assigns: %{build_run_seq: seq}} = socket) do
    pending_token = socket.assigns[:pending_build_artifact_token]

    socket =
      case result do
        {:ok, build_result} ->
          artifact_token = extract_artifact_token(build_result.artifact_result)

          if pending_token != artifact_token do
            _ = maybe_delete_token(pending_token)
          end

          # LiveView のメモリ常駐量を抑えるため、UI 表示に必要なキーのみを assigns へ保持する
          ui_result =
            build_result
            |> Map.take([
              :status,
              :exit_status,
              :duration_ms,
              :output_name,
              :artifact_size,
              :artifact_sha256,
              :diagnostics,
              :diagnostic_count,
              :stdout,
              :unmatched_stderr,
              :summary
            ])
            |> Map.put(:artifact_token, artifact_token)

          socket
          |> assign(:build_status, ui_result.status)
          |> assign(:build_result, ui_result)
          |> assign(:build_error, nil)
          |> assign(:pending_build_artifact_token, nil)
          |> replace_diagnostics(
            :build,
            DiagnosticParser.parse_build_result(build_result),
            :build_run_seq
          )

        {:error, reason} ->
          _ = maybe_delete_token(pending_token)

          socket
          |> assign(:build_status, :error)
          |> assign(:build_result, nil)
          |> assign(:build_error, format_build_error(reason))
          |> assign(:pending_build_artifact_token, nil)
          |> clear_diagnostics_for_source(:build, :build_run_seq)
      end

    {:noreply, socket}
  end

  def handle_async(:run_build, {:exit, reason}, socket) do
    if socket.assigns.build_status == :running do
      Logger.warning("EditorLive のビルド非同期タスクが異常終了しました: #{inspect(reason)}")
      _ = maybe_delete_token(socket.assigns[:pending_build_artifact_token])

      {:noreply,
       socket
       |> assign(:build_status, :error)
       |> assign(:build_result, nil)
       |> assign(:build_error, "ビルドの実行中に予期しないエラーが発生しました。")
       |> assign(:pending_build_artifact_token, nil)
       |> clear_diagnostics_for_source(:build, :build_run_seq)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:build_artifact_registered, seq, token}, socket)
      when is_integer(seq) and is_binary(token) do
    cond do
      socket.assigns.build_run_seq == seq and socket.assigns.build_status == :running ->
        if socket.assigns[:pending_build_artifact_token] != token do
          _ = maybe_delete_token(socket.assigns[:pending_build_artifact_token])
        end

        {:noreply, assign(socket, :pending_build_artifact_token, token)}

      socket.assigns.build_run_seq == seq and
          match?(%{artifact_token: ^token}, socket.assigns.build_result) ->
        # handle_async 完了の方が先に到着済みの同一トークンは有効な成果物として保持する
        {:noreply, socket}

      true ->
        # 既にキャンセル・リセット・再ビルド済みの孤児トークンを即座に回収する
        _ = BuildArtifactStore.delete(token)
        {:noreply, socket}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, socket) do
    cond do
      socket.assigns.session_pid == pid and socket.assigns.session_ref == ref ->
        {:noreply, handle_session_down(socket, reason)}

      socket.assigns.debug_session_pid == pid and socket.assigns.debug_session_ref == ref ->
        {:noreply, handle_debug_session_down(socket, reason)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket) do
    {:noreply, socket}
  end

  defp handle_validated_run_tests(code, socket) do
    if socket.assigns.test_status == :running do
      {:noreply,
       socket
       |> assign(:active_tab, :tests)
       |> assign(:test_error, "現在テストを実行中です。完了を待つか「テスト中断」を押してください。")}
    else
      test_run_seq = socket.assigns.test_run_seq + 1
      lv_pid = self()

      {:noreply,
       socket
       |> clear_flash()
       |> assign(:code, code)
       |> assign(:active_tab, :tests)
       |> assign(:test_status, :running)
       |> assign(:test_result, nil)
       |> assign(:test_error, nil)
       |> assign(:test_run_seq, test_run_seq)
       |> start_async(:run_tests, fn ->
         {test_run_seq, TestRunner.run(code, owner: lv_pid)}
       end)}
    end
  end

  defp assign_test_validation_error(socket, message) do
    socket =
      socket
      |> assign(:active_tab, :tests)
      |> assign(:test_error, message)

    if socket.assigns.test_status == :running do
      socket
    else
      socket
      |> assign(:test_status, :error)
      |> assign(:test_result, nil)
    end
  end

  defp maybe_cancel_running_tests(socket, true) do
    socket
    |> cancel_async(:run_tests)
    |> update(:test_run_seq, &(&1 + 1))
    |> assign(:test_status, :idle)
    |> assign(:test_result, nil)
    |> assign(:test_error, nil)
  end

  defp maybe_cancel_running_tests(socket, false), do: socket

  defp extract_test_code(params, fallback_code) do
    case Map.fetch(params, "code") do
      {:ok, code} when is_binary(code) -> {:ok, code}
      :error -> {:ok, fallback_code}
      _invalid -> {:error, :invalid_payload}
    end
  end

  defp handle_validated_run_query(expression, code, socket) do
    if socket.assigns.status == :running do
      {:noreply,
       append_output(socket, %{
         kind: :error,
         query: "",
         body: "現在クエリを実行中です。完了を待つか「停止 / リセット」を押してください。"
       })}
    else
      # 末尾の空白は 0' の文字コード記法に含まれ得るため QueryNormalizer に任せる。
      trimmed = String.trim_leading(expression)
      socket = socket |> clear_flash() |> assign(:code, code)

      case QueryNormalizer.normalize(trimmed) do
        {:error, reason} ->
          {:noreply,
           socket
           |> append_output(%{
             kind: :error,
             query: trimmed,
             body: format_execution_error(reason)
           })
           |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))}

        {:ok, _normalized} ->
          case active_session_pid(socket) do
            {:ok, session_pid} ->
              run_seq = socket.assigns.run_seq + 1

              {:noreply,
               socket
               |> assign(:status, :running)
               |> assign(:running_query, trimmed)
               |> assign(:run_seq, run_seq)
               |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))
               |> start_async(:run_execution, fn ->
                 {run_seq, execute_code_and_query(session_pid, code, trimmed)}
               end)}

            :stopped ->
              socket = mark_session_stopped(socket)

              {:noreply,
               socket
               |> append_output(%{
                 kind: :error,
                 query: trimmed,
                 body:
                   socket.assigns.session_error ||
                     "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"
               })
               |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))}
          end
      end
    end
  end

  defp active_session_pid(%{assigns: %{session_pid: pid}}) when is_pid(pid) do
    if Process.alive?(pid), do: {:ok, pid}, else: :stopped
  end

  defp active_session_pid(_socket), do: :stopped

  defp mark_session_stopped(%{assigns: %{session_pid: pid, session_ref: ref}} = socket)
       when is_pid(pid) do
    # 未処理の :DOWN メッセージを破棄せず取り出して終了理由を保持する
    reason =
      if is_reference(ref) do
        Process.demonitor(ref)

        receive do
          {:DOWN, ^ref, :process, ^pid, down_reason} -> down_reason
        after
          0 -> nil
        end
      else
        nil
      end

    error_message =
      cond do
        not is_nil(reason) ->
          format_session_error(reason)

        is_binary(socket.assigns.session_error) ->
          socket.assigns.session_error

        true ->
          "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"
      end

    socket
    |> clear_flash()
    |> assign(:session_pid, nil)
    |> assign(:session_ref, nil)
    |> assign(:status, :error)
    |> assign(:session_error, error_message)
  end

  defp mark_session_stopped(socket), do: socket

  defp execute_code_and_query(session_pid, code, query) do
    with {:ok, consult_output} <- Session.consult(session_pid, code),
         {:ok, query_output} <- Session.query(session_pid, query) do
      {:ok, consult_output, query_output}
    end
  end

  defp extract_run_params(%{"expression" => expression} = params, fallback_code)
       when is_binary(expression) do
    case Map.fetch(params, "code") do
      {:ok, code} when is_binary(code) -> {:ok, expression, code}
      :error -> {:ok, expression, fallback_code}
      _invalid -> {:error, :invalid_payload}
    end
  end

  defp extract_run_params(_params, _fallback_code), do: {:error, :invalid_payload}

  defp start_session(socket) do
    case DynamicSupervisor.start_child(MosaIde.SessionSupervisor, {Session, [owner: self()]}) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        socket
        |> assign(:session_pid, pid)
        |> assign(:session_ref, ref)
        |> assign(:session_error, nil)
        |> assign(:status, :idle)

      {:error, reason} ->
        Logger.warning("MosaIde.Session の起動に失敗しました: #{inspect(reason)}")

        socket
        |> assign(:session_pid, nil)
        |> assign(:session_ref, nil)
        |> assign(:session_error, format_session_error(reason))
        |> assign(:status, :error)
    end
  end

  defp restart_or_reset_session(%{assigns: %{session_pid: pid, session_ref: ref}} = socket)
       when is_pid(pid) do
    case Session.reset(pid) do
      :ok ->
        socket
        |> assign(:status, :idle)
        |> assign(:session_error, nil)

      {:error, _reason} ->
        if is_reference(ref), do: Process.demonitor(ref, [:flush])
        start_session(socket)
    end
  end

  defp restart_or_reset_session(socket), do: start_session(socket)

  # 出力ストリームへエントリを末尾追加し、最大件数（@max_outputs）以内に維持する
  defp append_output(socket, attrs) do
    id = socket.assigns.next_output_id
    entry = Map.put(attrs, :id, id)

    socket
    |> stream_insert(:outputs, entry, limit: -@max_outputs)
    |> assign(:has_outputs?, true)
    |> assign(:next_output_id, id + 1)
  end

  # 巨大バイナリを O(1) で弾きつつ、UTF-8 妥当性・ヌルバイト・文字数上限を順に判定する
  defp validate_query_length(expression) do
    cond do
      byte_size(expression) > @max_query_bytes ->
        {:error, "クエリのデータサイズが大きすぎます（最大 64 KB まで）。"}

      not String.valid?(expression) ->
        {:error, "無効な UTF-8 文字列が含まれています。"}

      String.contains?(expression, <<0>>) ->
        {:error, "クエリに利用できない制御文字が含まれています。"}

      String.length(expression) > @max_query_length ->
        {:error, "クエリが長すぎます（最大 #{@max_query_length} 文字まで）。"}

      true ->
        :ok
    end
  end

  defp validate_code_size(code) do
    if byte_size(code) > @max_code_bytes do
      {:error, "コードのデータサイズが大きすぎます（最大 256 KB まで）。"}
    else
      case ProcessHelper.validate_source_code(code) do
        :ok -> :ok
        {:error, :invalid_utf8} -> {:error, "無効な UTF-8 文字列が含まれています。"}
        {:error, :invalid_source} -> {:error, "ソースコードに利用できない制御文字が含まれています。"}
      end
    end
  end

  defp format_execution_error({:consult_failed, message}),
    do: "コードの読み込みエラー:\n#{message}"

  defp format_execution_error(:empty_query),
    do: "クエリを入力してください（例: X = hello.）。"

  defp format_execution_error(:unterminated_quote),
    do: "クエリ内の引用符（' または \"）が閉じられていません。"

  defp format_execution_error(:unterminated_comment),
    do: "クエリ内のブロックコメント（/* ... */）が閉じられていません。"

  defp format_execution_error(:newline_in_quote),
    do: "クォート文字列内に改行を含めることはできません。"

  defp format_execution_error(:multiple_goals),
    do: "1 回の実行につき 1 つのクエリ（ゴール）のみ指定できます。"

  defp format_execution_error(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  defp format_execution_error(:invalid_query),
    do: "クエリに利用できない制御文字が含まれています。"

  defp format_execution_error(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  defp format_execution_error({:write_failed, reason}),
    do: "一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  defp format_execution_error(:timeout),
    do: "クエリの実行がタイムアウトしたため、セッションを再起動しました。"

  defp format_execution_error(:output_overflow),
    do: "出力サイズが上限を超過したため中断しました。"

  defp format_execution_error(:busy),
    do: "セッションが他の処理を実行中です。"

  defp format_execution_error(:reset),
    do: "実行が中断され、セッションがリセットされました。"

  defp format_execution_error(:not_running),
    do: "Mosa セッションが停止しています。「停止 / リセット」を押して再起動してください。"

  defp format_execution_error({:process_exited, status}),
    do: "Mosa プロセスが異常終了しました（終了コード: #{status}）。セッションを自動復旧しました。"

  defp format_execution_error(other),
    do: "実行エラーが発生しました: #{inspect(other)}"

  defp format_session_error(:not_found),
    do: "mosa バイナリが見つかりません。環境変数 MOSA_BIN_PATH または PATH を確認してください。"

  defp format_session_error({:not_found, path}),
    do: "mosa バイナリが見つかりません: #{path}"

  defp format_session_error({:not_executable, path}),
    do: "mosa バイナリに実行権限がありません: #{path}"

  defp format_session_error({:unsupported_version, version}),
    do: "非対応の mosa バージョンです（#{inspect(version)}）。"

  defp format_session_error(:startup_timeout),
    do: "mosa の起動がタイムアウトしました。"

  defp format_session_error(:version_check_timeout),
    do: "mosa のバージョン確認がタイムアウトしました。"

  defp format_session_error({:work_dir_error, reason}),
    do: "セッション用一時ディレクトリの作成に失敗しました: #{inspect(reason)}"

  defp format_session_error({:invalid_work_dir, path}),
    do: "セッションの作業ディレクトリが見つかりません: #{path}"

  defp format_session_error({:spawn_failed, reason}),
    do: "mosa プロセスの起動に失敗しました: #{inspect(reason)}"

  defp format_session_error({:startup_exited, status}),
    do: "mosa が起動途中で終了しました（終了コード: #{status}）。"

  defp format_session_error(:startup_output_overflow),
    do: "mosa の起動出力サイズが上限を超過したため中断しました。"

  defp format_session_error({:restart_failed, reason}) do
    detail = reason |> format_session_error() |> String.trim_trailing("。")
    "Mosa セッションの再起動に失敗しました（#{detail}）。"
  end

  defp format_session_error(:killed),
    do: "Mosa セッションが強制終了されました。「停止 / リセット」を押して再起動してください。"

  defp format_session_error(other),
    do: "Mosa セッションが停止しました（#{inspect(other)}）。「停止 / リセット」を押して再起動してください。"

  # クエリ入力欄の最大文字数を返す
  defp max_query_length, do: @max_query_length

  # コードサイズの最大バイト数を返す
  defp max_code_bytes, do: @max_code_bytes

  # sessionStorage 退避用のキーを返す
  defp editor_storage_key, do: @editor_storage_key

  defp find_sample_preset(preset_id) do
    Enum.find(@sample_presets, &(&1.id == preset_id))
  end

  # Monaco Editor の初期オプションを構築する
  defp editor_opts do
    Map.merge(LiveMonacoEditor.default_opts(), %{
      "language" => "plaintext",
      "automaticLayout" => true,
      "wordWrap" => "on",
      "minimap" => %{"enabled" => false},
      "quickSuggestions" => %{
        "other" => true,
        "comments" => false,
        "strings" => false
      },
      "suggestOnTriggerCharacters" => true,
      "wordBasedSuggestions" => "off",
      "tabCompletion" => "on",
      "snippetSuggestions" => "inline"
    })
  end

  defp format_test_error(:not_found),
    do: "mosatest バイナリが見つかりません。環境変数 MOSATEST_BIN_PATH または MOSA_BIN_PATH、あるいは PATH を確認してください。"

  defp format_test_error({:not_found, path}),
    do: "mosatest バイナリが見つかりません: #{path}"

  defp format_test_error({:not_executable, path}),
    do: "mosatest バイナリに実行権限がありません: #{path}"

  defp format_test_error({:unsupported_version, version}),
    do: "非対応の mosatest バージョンです（#{inspect(version)}）。"

  defp format_test_error(:version_check_timeout),
    do: "mosatest のバージョン確認がタイムアウトしました。"

  defp format_test_error(:timeout),
    do: "テストの実行がタイムアウトしたため中断しました。"

  defp format_test_error(:output_overflow),
    do: "テスト出力サイズが上限を超過したため中断しました。"

  defp format_test_error(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  defp format_test_error(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  defp format_test_error({:write_failed, reason}),
    do: "テスト用一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  defp format_test_error({:work_dir_error, reason}),
    do: "テスト用一時ディレクトリの作成に失敗しました: #{inspect(reason)}"

  defp format_test_error({:spawn_failed, reason}),
    do: "mosatest プロセスの起動に失敗しました: #{inspect(reason)}"

  defp format_test_error(:cancelled),
    do: "テストの実行を中断しました。"

  defp format_test_error(other),
    do: "テストの実行エラーが発生しました: #{inspect(other)}"

  # デバッガ操作用ヘルパー群
  defp handle_validated_start_debug(expression, code, socket) do
    if socket.assigns.debug_busy? do
      {:noreply,
       assign(
         socket,
         :debug_error,
         "現在デバッグ処理を実行中です。完了を待つか「停止 / リセット」を押してください。"
       )}
    else
      trimmed = String.trim_leading(expression)
      socket = socket |> clear_flash() |> assign(:code, code)

      case QueryNormalizer.normalize(trimmed) do
        {:error, reason} ->
          {:noreply,
           socket
           |> assign_debug_validation_error(format_debug_error(reason))
           |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))}

        {:ok, _normalized} ->
          case ensure_debug_session(socket) do
            {:ok, debug_pid, socket} ->
              seq = socket.assigns.debug_run_seq + 1

              {:noreply,
               socket
               |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))
               |> assign(:debug_phase, :idle)
               |> assign(:debug_busy?, true)
               |> assign(:debug_query, trimmed)
               |> assign(:debug_entries, [])
               |> assign(:debug_total_steps, 0)
               |> assign(:debug_goal_stack, [])
               |> assign(:debug_output_lines, [])
               |> assign(:debug_error, nil)
               |> assign(:debug_run_seq, seq)
               |> start_async(:run_debug, fn ->
                 {seq, :start, DebugSession.start_trace(debug_pid, code, trimmed)}
               end)}

            {:error, reason, socket} ->
              {:noreply,
               socket
               |> assign(:query_form, to_form(%{"expression" => expression}, as: :query))
               |> assign(:debug_phase, :error)
               |> assign(:debug_error, format_session_error(reason))}
          end
      end
    end
  end

  defp handle_validated_debug_step(command, socket) do
    cond do
      socket.assigns.debug_busy? ->
        {:noreply,
         assign(
           socket,
           :debug_error,
           "現在デバッグ処理を実行中です。完了を待つか「停止 / リセット」を押してください。"
         )}

      socket.assigns.debug_phase not in [:paused, :awaiting_choice] ->
        {:noreply,
         assign(
           socket,
           :debug_error,
           "現在はデバッグ操作を実行できない状態です。まず「ステップデバッグ開始」を押してください。"
         )}

      true ->
        case active_debug_session_pid(socket) do
          {:ok, debug_pid} ->
            seq = socket.assigns.debug_run_seq + 1

            {:noreply,
             socket
             |> clear_flash()
             |> assign(:debug_busy?, true)
             |> assign(:debug_error, nil)
             |> assign(:debug_run_seq, seq)
             |> start_async(:run_debug, fn ->
               {seq, command, DebugSession.step(debug_pid, command)}
             end)}

          :stopped ->
            {:noreply, mark_debug_session_stopped(socket)}
        end
    end
  end

  defp ensure_debug_session(socket) do
    case active_debug_session_pid(socket) do
      {:ok, pid} ->
        {:ok, pid, socket}

      :stopped ->
        socket = cleanup_stale_debug_monitor(socket)

        case DynamicSupervisor.start_child(
               MosaIde.SessionSupervisor,
               {DebugSession, [owner: self()]}
             ) do
          {:ok, pid} ->
            ref = Process.monitor(pid)

            {:ok, pid,
             socket
             |> assign(:debug_session_pid, pid)
             |> assign(:debug_session_ref, ref)}

          {:error, reason} ->
            Logger.warning("MosaIde.DebugSession の起動に失敗しました: #{inspect(reason)}")
            {:error, reason, socket}
        end
    end
  end

  defp active_debug_session_pid(%{assigns: %{debug_session_pid: pid}}) when is_pid(pid) do
    if Process.alive?(pid), do: {:ok, pid}, else: :stopped
  end

  defp active_debug_session_pid(_socket), do: :stopped

  defp cleanup_stale_debug_monitor(%{assigns: %{debug_session_ref: ref}} = socket)
       when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    socket
    |> assign(:debug_session_pid, nil)
    |> assign(:debug_session_ref, nil)
  end

  defp cleanup_stale_debug_monitor(socket) do
    socket
    |> assign(:debug_session_pid, nil)
    |> assign(:debug_session_ref, nil)
  end

  defp mark_debug_session_stopped(
         %{assigns: %{debug_session_pid: pid, debug_session_ref: ref}} = socket
       )
       when is_pid(pid) do
    reason =
      if is_reference(ref) do
        Process.demonitor(ref)

        receive do
          {:DOWN, ^ref, :process, ^pid, down_reason} -> down_reason
        after
          0 -> nil
        end
      else
        nil
      end

    error_message =
      cond do
        not is_nil(reason) ->
          format_session_error(reason)

        is_binary(socket.assigns.debug_error) ->
          socket.assigns.debug_error

        true ->
          "デバッグセッションが停止しています。再度「ステップデバッグ開始」または「停止 / リセット」を押してください。"
      end

    socket
    |> assign(:debug_session_pid, nil)
    |> assign(:debug_session_ref, nil)
    |> assign(:debug_phase, :error)
    |> assign(:debug_busy?, false)
    |> assign(:debug_error, error_message)
  end

  defp mark_debug_session_stopped(socket) do
    socket
    |> assign(:debug_phase, :error)
    |> assign(:debug_busy?, false)
    |> assign(
      :debug_error,
      socket.assigns.debug_error ||
        "デバッグセッションが停止しています。再度「ステップデバッグ開始」または「停止 / リセット」を押してください。"
    )
  end

  defp reset_debug_state(socket) do
    socket =
      socket
      |> cancel_async(:run_debug)
      |> update(:debug_run_seq, &(&1 + 1))

    socket =
      case socket.assigns.debug_session_pid do
        pid when is_pid(pid) ->
          # デバッガはオンデマンド起動方針のため、リセット時は再起動せず完全停止して資源を解放する
          socket = cleanup_stale_debug_monitor(socket)
          DebugSession.stop(pid)
          socket

        _nil ->
          socket
      end

    socket
    |> assign(:debug_phase, :idle)
    |> assign(:debug_busy?, false)
    |> assign(:debug_query, nil)
    |> assign(:debug_entries, [])
    |> assign(:debug_total_steps, 0)
    |> assign(:debug_goal_stack, [])
    |> assign(:debug_output_lines, [])
    |> assign(:debug_error, nil)
  end

  defp apply_debug_step_result(socket, op, step_result) do
    start_step = socket.assigns.debug_total_steps + 1

    numbered_entries =
      step_result.entries
      |> Enum.with_index(start_step)
      |> Enum.map(fn {entry, step_num} ->
        %{
          step: step_num,
          port: entry.port,
          depth: entry.depth,
          goal: entry.goal,
          leashed?: entry.leashed?
        }
      end)

    next_total_steps = socket.assigns.debug_total_steps + length(numbered_entries)

    next_entries =
      (socket.assigns.debug_entries ++ numbered_entries)
      |> Enum.take(-@max_trace_entries)

    next_output_lines =
      merge_debug_output_lines(
        socket.assigns.debug_output_lines,
        op,
        step_result.output_lines
      )
      |> Enum.take(-@max_debug_output_lines)

    next_goal_stack = if op == :goals, do: step_result.goal_stack, else: []

    socket
    |> assign(:debug_phase, step_result.status)
    |> assign(:debug_busy?, false)
    |> assign(:debug_entries, next_entries)
    |> assign(:debug_total_steps, next_total_steps)
    |> assign(:debug_goal_stack, next_goal_stack)
    |> assign(:debug_output_lines, next_output_lines)
    |> assign(:debug_error, nil)
  end

  # :accept_solution（Enter 確定）時に mosa が出力する単独ピリオド "." を直前の解出力行へ結合する
  defp merge_debug_output_lines([], :accept_solution, ["." | rest]) do
    rest
  end

  defp merge_debug_output_lines(existing, :accept_solution, ["." | rest])
       when existing != [] do
    {prefix, [last]} = Enum.split(existing, -1)
    prefix ++ [last <> "." | rest]
  end

  defp merge_debug_output_lines(existing, _op, new_lines) do
    existing ++ new_lines
  end

  defp apply_debug_step_error(socket, reason) do
    keep_phase? =
      case reason do
        :invalid_command -> true
        {:invalid_command, _cmd, _phase} -> true
        _other -> false
      end

    socket =
      socket
      |> assign(:debug_busy?, false)
      |> assign(:debug_error, format_debug_error(reason))

    if keep_phase? do
      socket
    else
      assign(socket, :debug_phase, :error)
    end
  end

  defp assign_debug_validation_error(socket, message) do
    socket = assign(socket, :debug_error, message)

    if socket.assigns.debug_busy? or socket.assigns.debug_phase in [:paused, :awaiting_choice] do
      socket
    else
      assign(socket, :debug_phase, :error)
    end
  end

  defp handle_session_down(socket, reason) do
    if reason != :normal do
      Logger.warning("MosaIde.Session プロセスが終了しました: #{inspect(reason)}")
    end

    error_message = format_session_error(reason)
    was_running? = socket.assigns.status == :running
    running_query = socket.assigns.running_query || ""

    socket =
      socket
      |> clear_flash()
      |> assign(:session_pid, nil)
      |> assign(:session_ref, nil)
      |> assign(:status, :error)
      |> assign(:session_error, error_message)

    if was_running? do
      socket
      |> cancel_async(:run_execution)
      |> clear_diagnostics_for_source(:consult, :run_seq)
      |> update(:run_seq, &(&1 + 1))
      |> assign(:running_query, nil)
      |> append_output(%{kind: :error, query: running_query, body: error_message})
    else
      socket
    end
  end

  defp handle_debug_session_down(socket, reason) do
    if reason != :normal do
      Logger.warning("MosaIde.DebugSession プロセスが終了しました: #{inspect(reason)}")
    end

    error_message = format_session_error(reason)
    was_busy? = socket.assigns.debug_busy?

    socket =
      socket
      |> clear_flash()
      |> assign(:debug_session_pid, nil)
      |> assign(:debug_session_ref, nil)
      |> assign(:debug_phase, :error)
      |> assign(:debug_busy?, false)
      |> assign(:debug_error, error_message)

    if was_busy? do
      socket
      |> cancel_async(:run_debug)
      |> clear_diagnostics_for_source(:debug, :debug_run_seq)
      |> update(:debug_run_seq, &(&1 + 1))
    else
      socket
    end
  end

  defp max_trace_entries, do: @max_trace_entries

  defp format_debug_error(:empty_query),
    do: "デバッグするクエリを入力してください（例: grandparent(alice, Who).）。"

  defp format_debug_error(:invalid_command),
    do: "不正なデバッグコマンドを受信しました。"

  defp format_debug_error({:invalid_command, _cmd, :paused}),
    do: "一時停止中に利用できないデバッグコマンドです。"

  defp format_debug_error({:invalid_command, _cmd, :awaiting_choice}),
    do: "選択点待機中に利用できないデバッグコマンドです。"

  defp format_debug_error({:invalid_state, _phase}),
    do: "現在はデバッグ操作を実行できない状態です。まず「ステップデバッグ開始」を押してください。"

  defp format_debug_error(:busy),
    do: "現在デバッグ処理を実行中です。完了を待つか「停止 / リセット」を押してください。"

  defp format_debug_error(:not_running),
    do: "デバッグセッションが停止しています。再度「ステップデバッグ開始」または「停止 / リセット」を押してください。"

  defp format_debug_error(:timeout),
    do: "デバッグ処理がタイムアウトしたため、デバッグセッションを再起動しました。"

  defp format_debug_error(:reset),
    do: "デバッグが中断され、セッションがリセットされました。"

  defp format_debug_error({:process_exited, status}),
    do: "Mosa デバッグプロセスが異常終了しました（終了コード: #{status}）。"

  defp format_debug_error(reason), do: format_execution_error(reason)

  # ビルド実行用ヘルパー群
  defp handle_validated_run_build(code, output_name, opts_map, socket) do
    if socket.assigns.build_status == :running do
      {:noreply,
       socket
       |> assign(:active_tab, :build)
       |> assign(:build_error, "現在ビルドを実行中です。完了を待つか「ビルド中断」を押してください。")}
    else
      _ = maybe_delete_artifact(socket.assigns.build_result)
      _ = maybe_delete_token(socket.assigns[:pending_build_artifact_token])
      build_run_seq = socket.assigns.build_run_seq + 1
      lv_pid = self()

      {:noreply,
       socket
       |> clear_flash()
       |> assign(:code, code)
       |> assign(:active_tab, :build)
       |> assign(:build_form, build_form_from_values(output_name, opts_map))
       |> assign(:build_status, :running)
       |> assign(:build_result, nil)
       |> assign(:build_error, nil)
       |> assign(:build_run_seq, build_run_seq)
       |> assign(:pending_build_artifact_token, nil)
       |> start_async(:run_build, fn ->
         async_pid = self()

         result =
           Builder.build(code,
             output_name: output_name,
             interactive: opts_map.interactive,
             debug: opts_map.debug,
             verbose: opts_map.verbose,
             owner: lv_pid,
             on_artifact: fn artifact_path, metadata ->
               case BuildArtifactStore.put(artifact_path, metadata, owner: lv_pid) do
                 {:ok, artifact_info} ->
                   # 保管処理の途中で cancel_build / reset_session により非同期タスクが終了していた場合は孤児成果物を即座に削除する
                   if Process.alive?(async_pid) do
                     # File.rm_rf 実行中のキャンセル競合でも即座に回収できるよう LiveView 側へ登録トークンを通知する
                     send(
                       lv_pid,
                       {:build_artifact_registered, build_run_seq, artifact_info.token}
                     )

                     {:ok, artifact_info}
                   else
                     _ = BuildArtifactStore.delete(artifact_info.token)
                     {:error, :cancelled}
                   end

                 {:error, _reason} = error ->
                   error
               end
             end,
             on_artifact_cancel: fn
               %{token: token} when is_binary(token) ->
                 _ = BuildArtifactStore.delete(token)
                 :ok

               _other ->
                 :ok
             end
           )

         {build_run_seq, result}
       end)}
    end
  end

  defp extract_build_params(params, fallback_code) do
    with {:ok, code} <- extract_test_code(params, fallback_code),
         {:ok, output_name} <- extract_build_output_name(params),
         {:ok, interactive} <- extract_build_boolean(params, "interactive"),
         {:ok, debug} <- extract_build_boolean(params, "debug"),
         {:ok, verbose} <- extract_build_boolean(params, "verbose") do
      {:ok, code, output_name, %{interactive: interactive, debug: debug, verbose: verbose}}
    end
  end

  defp extract_build_output_name(params) do
    case Map.fetch(params, "output_name") do
      {:ok, name} when is_binary(name) -> {:ok, name}
      :error -> {:ok, "main"}
      _invalid -> {:error, :invalid_payload}
    end
  end

  defp extract_build_boolean(params, key) do
    case Map.fetch(params, key) do
      :error -> {:ok, false}
      {:ok, true} -> {:ok, true}
      {:ok, "true"} -> {:ok, true}
      {:ok, false} -> {:ok, false}
      {:ok, "false"} -> {:ok, false}
      _invalid -> {:error, :invalid_payload}
    end
  end

  defp validate_build_output_name(output_name) do
    case Builder.validate_output_name(output_name) do
      {:ok, normalized} ->
        {:ok, normalized}

      {:error, :invalid_output_name} ->
        {:error,
         "出力ファイル名（-o）が不正です。1〜64文字の英数字・日本語（2文字目以降は . _ - 可）を指定してください（末尾の . や ..、.pl 拡張子は不可）。"}
    end
  end

  defp maybe_preserve_build_form(socket, output_name, opts_map) do
    if socket.assigns.build_status != :running do
      preserved_output_name =
        if safe_display_output_name?(output_name) do
          output_name
        else
          socket.assigns.build_form[:output_name].value || "main"
        end

      assign(socket, :build_form, build_form_from_values(preserved_output_name, opts_map))
    else
      socket
    end
  end

  defp safe_display_output_name?(name) when is_binary(name) do
    String.valid?(name) and
      not String.contains?(name, <<0>>) and
      String.length(name) <= 64
  end

  defp safe_display_output_name?(_invalid), do: false

  defp build_form_from_values(output_name, opts_map) do
    to_form(
      %{
        "output_name" => output_name,
        "interactive" => to_string(opts_map.interactive),
        "debug" => to_string(opts_map.debug),
        "verbose" => to_string(opts_map.verbose)
      },
      as: :build
    )
  end

  defp assign_build_validation_error(socket, message) do
    socket =
      socket
      |> assign(:active_tab, :build)
      |> assign(:build_error, message)

    # 実行中や直前のビルド結果・成果物が存在する場合は送信前バリデーションエラーで破棄しない
    if socket.assigns.build_status == :running or not is_nil(socket.assigns.build_result) do
      socket
    else
      assign(socket, :build_status, :error)
    end
  end

  defp maybe_cancel_running_build(socket, true) do
    _ = maybe_delete_artifact(socket.assigns.build_result)
    _ = maybe_delete_token(socket.assigns[:pending_build_artifact_token])

    socket
    |> cancel_async(:run_build)
    |> update(:build_run_seq, &(&1 + 1))
    |> assign(:build_status, :idle)
    |> assign(:build_result, nil)
    |> assign(:build_error, nil)
    |> assign(:pending_build_artifact_token, nil)
  end

  defp maybe_cancel_running_build(socket, false) do
    # 完了済みビルド結果と成果物を保持しつつ、直前の送信前バリデーションエラー等の残留表示をクリアする
    if not is_nil(socket.assigns.build_result) and not is_nil(socket.assigns.build_error) do
      assign(socket, :build_error, nil)
    else
      socket
    end
  end

  defp extract_artifact_token(%{token: token}) when is_binary(token), do: token
  defp extract_artifact_token(_other), do: nil

  defp maybe_delete_artifact(%{artifact_token: token}) when is_binary(token) do
    maybe_delete_token(token)
  end

  defp maybe_delete_artifact(_other), do: :ok

  defp maybe_delete_token(token) when is_binary(token) do
    _ = BuildArtifactStore.delete(token)
    :ok
  end

  defp maybe_delete_token(_other), do: :ok

  defp cleanup_orphaned_build_result({:ok, %{artifact_result: %{token: token}}})
       when is_binary(token) do
    _ = BuildArtifactStore.delete(token)
    :ok
  end

  defp cleanup_orphaned_build_result(_other), do: :ok

  defp format_build_error(:not_found),
    do: "mosac バイナリが見つかりません。環境変数 MOSAC_BIN_PATH または MOSA_BIN_PATH、あるいは PATH を確認してください。"

  defp format_build_error({:not_found, path}),
    do: "mosac バイナリが見つかりません: #{path}"

  defp format_build_error({:not_executable, path}),
    do: "mosac バイナリに実行権限がありません: #{path}"

  defp format_build_error({:unsupported_version, version}),
    do: "非対応の mosac バージョンです（#{inspect(version)}）。"

  defp format_build_error(:version_check_timeout),
    do: "mosac のバージョン確認がタイムアウトしました。"

  defp format_build_error(:timeout),
    do: "ビルドがタイムアウトしたため中断しました。"

  defp format_build_error(:output_overflow),
    do: "ビルド出力サイズが上限を超過したため中断しました。"

  defp format_build_error(:invalid_utf8),
    do: "無効な UTF-8 文字列が含まれています。"

  defp format_build_error(:invalid_source),
    do: "ソースコードに利用できない制御文字が含まれています。"

  defp format_build_error(:invalid_output_name),
    do: "出力ファイル名（-o）が不正です。1〜64文字の英数字・日本語（2文字目以降は . _ - 可）を指定してください。"

  defp format_build_error({:artifact_too_large, size, limit}),
    do:
      "生成された実行ファイルのサイズが上限を超えています（#{EditorComponents.format_byte_size(size)} / 上限 #{EditorComponents.format_byte_size(limit)}）。"

  defp format_build_error(:artifact_missing),
    do: "ビルドは終了しましたが、生成された実行ファイルを確認できませんでした。"

  defp format_build_error({:artifact_callback_failed, :store_full}),
    do: "ビルド成果物ストアの容量または件数上限に達しているため保管できませんでした。"

  defp format_build_error({:artifact_callback_failed, :not_running}),
    do: "ビルド成果物ストアが停止しているため保管できませんでした。"

  defp format_build_error({:artifact_callback_failed, reason}),
    do: "ビルド成果物の保管中にエラーが発生しました: #{inspect(reason)}"

  defp format_build_error({:write_failed, reason}),
    do: "ビルド用一時ファイルの書き出しに失敗しました: #{inspect(reason)}"

  defp format_build_error({:work_dir_error, reason}),
    do: "ビルド用一時ディレクトリの作成に失敗しました: #{inspect(reason)}"

  defp format_build_error({:spawn_failed, reason}),
    do: "mosac プロセスの起動に失敗しました: #{inspect(reason)}"

  defp format_build_error(:cancelled),
    do: "ビルドの実行を中断しました。"

  defp format_build_error(other),
    do: "ビルドの実行エラーが発生しました: #{inspect(other)}"

  # 診断マーカー（prolog:diagnostics / prolog:reveal_line）連携ヘルパー
  # 編集前の実行も結果パネルと成果物を更新する。診断の表示・消去だけを抑止する。
  defp invalidate_running_diagnostics(socket) do
    runs = Map.take(socket.assigns, [:run_seq, :test_run_seq, :debug_run_seq, :build_run_seq])
    assign(socket, :invalidated_runs, runs)
  end

  defp diagnostics_invalidated?(socket, run_key) do
    run_key != nil and
      get_in(socket.assigns, [:invalidated_runs, run_key]) == socket.assigns[run_key]
  end

  # 診断はソース（:consult / :debug / :test / :build）ごとに管理する。
  # 指定ソースの診断だけを差し替え、他ソースの診断は保持したまま全件を送信する。
  defp replace_diagnostics(socket, sources, diagnostics, run_key) do
    sources = List.wrap(sources)

    if diagnostics_invalidated?(socket, run_key) do
      socket
    else
      current = socket.assigns[:diagnostics] || []
      kept = Enum.reject(current, &(&1.source in sources))

      # 消す対象も追加対象もない場合は、不要な push_event を送らない
      if kept == current and diagnostics == [] do
        socket
      else
        merged = Enum.sort_by(kept ++ diagnostics, &{&1.line, &1.column || 0})
        put_diagnostics(socket, merged)
      end
    end
  end

  # 編集・プリセット切替・セッションリセット時は全ソースを消去し、クライアントへ確実に通知する
  defp clear_all_diagnostics(socket), do: put_diagnostics(socket, [])

  defp put_diagnostics(socket, diagnostics) do
    socket
    |> assign(:diagnostics, diagnostics)
    |> push_event("prolog:diagnostics", %{
      markers: DiagnosticParser.to_monaco_markers(diagnostics)
    })
  end

  defp clear_diagnostics_for_source(socket, source, run_key \\ nil) do
    replace_diagnostics(socket, source, [], run_key)
  end

  defp tag_diagnostics_source(diagnostics, source) do
    Enum.map(diagnostics, &%{&1 | source: source})
  end

  defp parse_reveal_position(params) when is_map(params) do
    with {:ok, line} <- parse_clamped_pos_int(Map.get(params, "line"), 1_000_000),
         {:ok, column} <-
           parse_optional_clamped_pos_int(Map.get(params, "column"), 1, 100_000) do
      {:ok, line, column}
    end
  end

  defp parse_clamped_pos_int(val, max_val) when is_integer(val) and val >= 1 do
    {:ok, min(val, max_val)}
  end

  defp parse_clamped_pos_int(val, max_val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {num, ""} when num >= 1 -> {:ok, min(num, max_val)}
      _invalid -> :error
    end
  end

  defp parse_clamped_pos_int(_invalid, _max_val), do: :error

  defp parse_optional_clamped_pos_int(nil, default, _max_val), do: {:ok, default}
  defp parse_optional_clamped_pos_int("", default, _max_val), do: {:ok, default}

  defp parse_optional_clamped_pos_int(val, _default, max_val),
    do: parse_clamped_pos_int(val, max_val)
end
