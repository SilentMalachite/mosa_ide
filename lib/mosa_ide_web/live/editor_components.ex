defmodule MosaIdeWeb.EditorComponents do
  @moduledoc """
  `MosaIdeWeb.EditorLive` で使用する UI パネル向け Function Component 群。

  ヘッダ・結果タブバー・出力結果・テスト結果・デバッガ・ビルド各パネルの描画および
  表示専用ラベル・バッジスタイル・サイズ整形を担当する。
  """
  use MosaIdeWeb, :html

  alias MosaIde.TraceParser

  @doc """
  IDE 画面上部のヘッダ（タイトル・セッション状態バッジ・ナビゲーション）を描画する。
  """
  attr :status, :atom, required: true

  def ide_header(assigns) do
    ~H"""
    <header class="navbar shrink-0 border-b border-base-300 bg-base-100 px-4 sm:px-6">
      <div class="flex flex-1 items-center gap-3">
        <.link navigate={~p"/editor"} class="text-base font-bold tracking-tight">
          Mosa-Prolog IDE
        </.link>
        <span id="session-status-badge" class={["badge badge-sm", status_badge_class(@status)]}>
          {status_label(@status)}
        </span>
      </div>

      <nav aria-label="主要ナビゲーション" class="flex flex-none items-center gap-3">
        <.link navigate={~p"/"} class="btn btn-ghost btn-sm">
          ホーム
        </.link>
        <Layouts.theme_toggle />
      </nav>
    </header>
    """
  end

  @doc """
  コードエディタ上部に診断メッセージ一覧と該当行へのジャンプボタンを描画する。
  """
  attr :diagnostics, :list, required: true

  def diagnostics_bar(assigns) do
    has_error? = Enum.any?(assigns.diagnostics, &(&1.severity != :warning))
    assigns = assign(assigns, :has_error?, has_error?)

    ~H"""
    <div
      :if={@diagnostics != []}
      id="editor-diagnostics-bar"
      role="region"
      aria-label="エディタ診断一覧"
      class={[
        "shrink-0 max-h-36 overflow-y-auto space-y-1.5 border-b px-4 py-2 text-xs",
        if(@has_error?,
          do: "border-error/30 bg-error/10",
          else: "border-warning/40 bg-warning/10"
        )
      ]}
    >
      <div class={[
        "flex items-center justify-between gap-2 font-semibold",
        if(@has_error?, do: "text-error", else: "text-warning")
      ]}>
        <span>診断メッセージ（{length(@diagnostics)}件）</span>
        <span :if={length(@diagnostics) > 5} class="font-normal opacity-80">
          先頭 5 件を表示中
        </span>
      </div>
      <ul class="space-y-1">
        <li
          :for={{diag, idx} <- Enum.with_index(Enum.take(@diagnostics, 5), 1)}
          class="flex flex-wrap items-center gap-2"
        >
          <button
            type="button"
            id={"reveal-diagnostic-#{idx}"}
            phx-click="reveal_diagnostic_line"
            phx-value-line={diag.line}
            phx-value-column={diag.column || 1}
            class={[
              "btn btn-xs font-mono",
              if(diag.severity == :warning,
                do: "btn-warning btn-outline",
                else: "btn-error btn-outline"
              )
            ]}
          >
            {if diag.column, do: "#{diag.line}:#{diag.column}", else: "#{diag.line}行目"}へ移動
          </button>
          <span class="font-mono break-all text-base-content/90">{diag.message}</span>
        </li>
      </ul>
    </div>
    """
  end

  @doc """
  結果ペイン上部のタブ切り替えバーおよびテスト実行・クリア操作バーを描画する。
  """
  attr :active_tab, :atom, required: true
  attr :test_form, Phoenix.HTML.Form, required: true
  attr :initial_code, :string, required: true
  attr :test_status, :atom, required: true
  attr :test_result, :map, default: nil
  attr :debug_phase, :atom, required: true
  attr :debug_busy?, :boolean, required: true
  attr :build_status, :atom, required: true
  attr :build_result, :map, default: nil
  attr :build_error, :string, default: nil
  attr :tablist_hook, :string, required: true

  def results_tab_bar(assigns) do
    ~H"""
    <div class="flex shrink-0 flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-2">
      <div
        id="results-tablist"
        phx-hook={@tablist_hook}
        role="tablist"
        aria-label="結果表示の切り替え"
        class="tabs tabs-border tabs-sm"
      >
        <button
          type="button"
          id="tab-output"
          role="tab"
          tabindex={if @active_tab == :output, do: "0", else: "-1"}
          aria-selected={to_string(@active_tab == :output)}
          aria-controls="output-tabpanel"
          phx-click="switch_tab"
          phx-value-tab="output"
          class={[
            "tab min-h-11 sm:min-h-8 font-semibold",
            @active_tab == :output && "tab-active"
          ]}
        >
          <span id="output-pane-heading">出力結果</span>
        </button>
        <button
          type="button"
          id="tab-tests"
          role="tab"
          tabindex={if @active_tab == :tests, do: "0", else: "-1"}
          aria-selected={to_string(@active_tab == :tests)}
          aria-controls="test-runner-panel"
          phx-click="switch_tab"
          phx-value-tab="tests"
          class={[
            "tab min-h-11 sm:min-h-8 gap-1.5 font-semibold",
            @active_tab == :tests && "tab-active"
          ]}
        >
          <span>テスト結果</span>
          <span
            :if={@test_status != :idle}
            id="test-tab-badge"
            class={["badge badge-xs", test_status_badge_class(@test_status)]}
          >
            {test_status_label(@test_status, @test_result)}
          </span>
        </button>
        <button
          type="button"
          id="tab-debug"
          role="tab"
          tabindex={if @active_tab == :debug, do: "0", else: "-1"}
          aria-selected={to_string(@active_tab == :debug)}
          aria-controls="debug-panel"
          phx-click="switch_tab"
          phx-value-tab="debug"
          class={[
            "tab min-h-11 sm:min-h-8 gap-1.5 font-semibold",
            @active_tab == :debug && "tab-active"
          ]}
        >
          <span>デバッガ</span>
          <span
            :if={@debug_phase != :idle or @debug_busy?}
            id="debug-tab-badge"
            class={["badge badge-xs", debug_badge_class(@debug_phase, @debug_busy?)]}
          >
            {debug_status_label(@debug_phase, @debug_busy?)}
          </span>
        </button>
        <button
          type="button"
          id="tab-build"
          role="tab"
          tabindex={if @active_tab == :build, do: "0", else: "-1"}
          aria-selected={to_string(@active_tab == :build)}
          aria-controls="build-panel"
          phx-click="switch_tab"
          phx-value-tab="build"
          class={[
            "tab min-h-11 sm:min-h-8 gap-1.5 font-semibold",
            @active_tab == :build && "tab-active"
          ]}
        >
          <span>ビルド</span>
          <span
            :if={@build_status != :idle}
            id="build-tab-badge"
            class={[
              "badge badge-xs",
              build_status_badge_class(build_tab_badge_status(@build_status, @build_error))
            ]}
          >
            {build_status_label(
              build_tab_badge_status(@build_status, @build_error),
              @build_result
            )}
          </span>
        </button>
      </div>

      <div class="flex flex-wrap items-center gap-1.5">
        <.form
          for={@test_form}
          id="test-runner-form"
          phx-submit="run_tests"
          class="inline-flex items-center"
        >
          <input
            type="hidden"
            id="test-code"
            name={@test_form[:code].name}
            value={@initial_code}
            phx-update="ignore"
          />
          <button
            type="submit"
            id="run-tests-button"
            disabled={@test_status == :running}
            aria-busy={to_string(@test_status == :running)}
            class="btn btn-secondary btn-xs min-h-11 sm:min-h-8"
          >
            {if @test_status == :running, do: "テスト実行中...", else: "テスト実行"}
          </button>
        </.form>

        <button
          :if={@test_status == :running}
          type="button"
          id="cancel-tests-button"
          phx-click="cancel_tests"
          class="btn btn-outline btn-warning btn-xs min-h-11 sm:min-h-8"
        >
          テスト中断
        </button>

        <button
          :if={@active_tab == :output}
          type="button"
          id="clear-output-button"
          phx-click="clear_output"
          class="btn btn-ghost btn-xs min-h-11 sm:min-h-8"
        >
          クリア
        </button>

        <button
          :if={@active_tab == :tests}
          type="button"
          id="clear-test-results-button"
          phx-click="clear_test_results"
          class="btn btn-ghost btn-xs min-h-11 sm:min-h-8"
        >
          クリア
        </button>

        <button
          :if={@active_tab == :debug}
          type="button"
          id="clear-debug-button"
          phx-click="clear_debug"
          disabled={@debug_busy? or @debug_phase in [:paused, :awaiting_choice]}
          class="btn btn-ghost btn-xs min-h-11 sm:min-h-8"
        >
          クリア
        </button>

        <button
          :if={@active_tab == :build}
          type="button"
          id="clear-build-button"
          phx-click="clear_build"
          disabled={@build_status == :running}
          class="btn btn-ghost btn-xs min-h-11 sm:min-h-8"
        >
          クリア
        </button>
      </div>
    </div>
    """
  end

  @doc """
  クエリ実行結果を表示する出力結果タブパネルを描画する。
  """
  attr :active_tab, :atom, required: true
  attr :status, :atom, required: true
  attr :has_outputs?, :boolean, required: true
  attr :outputs_stream, :any, required: true
  attr :panel_hook, :string, required: true

  def output_panel(assigns) do
    ~H"""
    <div
      id="output-tabpanel"
      role="tabpanel"
      aria-labelledby="tab-output"
      hidden={@active_tab != :output}
      class={["flex flex-1 min-h-0 flex-col", @active_tab != :output && "hidden"]}
    >
      <div
        id="output-panel"
        phx-hook={@panel_hook}
        role="log"
        tabindex="0"
        aria-live="polite"
        aria-atomic="false"
        aria-busy={to_string(@status == :running)}
        class="flex-1 min-h-0 overflow-y-auto p-4 font-mono text-sm focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary/50"
      >
        <p :if={not @has_outputs?} id="output-empty-state" class="text-base-content/60">
          クエリを入力して「実行」を押すと、ここに結果が表示されます。
        </p>

        <ul
          id="output-list"
          phx-update="stream"
          class={["space-y-3", not @has_outputs? && "hidden"]}
        >
          <li
            :for={{dom_id, entry} <- @outputs_stream}
            id={dom_id}
            class={[
              "rounded-box border p-3",
              entry.kind == :error && "border-error/40 bg-error/10 text-error",
              entry.kind == :info && "border-base-300 bg-base-200/70"
            ]}
          >
            <p :if={entry.query != ""} class="mb-1 text-xs font-semibold opacity-80">
              ?- {entry.query}
            </p>
            <p class="whitespace-pre-wrap break-words">{entry.body}</p>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  @doc """
  `mosatest` のテスト実行結果を表示するテスト結果タブパネルを描画する。
  """
  attr :active_tab, :atom, required: true
  attr :test_status, :atom, required: true
  attr :test_result, :map, default: nil
  attr :test_error, :string, default: nil

  def test_panel(assigns) do
    ~H"""
    <div
      id="test-runner-panel"
      role="tabpanel"
      tabindex="0"
      aria-labelledby="tab-tests"
      aria-busy={to_string(@test_status == :running)}
      hidden={@active_tab != :tests}
      class={[
        "flex-1 min-h-0 overflow-y-auto p-4 text-sm space-y-3 focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary/50",
        @active_tab != :tests && "hidden"
      ]}
    >
      <div
        :if={@test_status == :running}
        id="test-running-indicator"
        role="status"
        class="flex items-center gap-2 rounded-box border border-info/40 bg-info/10 p-3 text-info"
      >
        <span class="loading loading-spinner loading-xs" aria-hidden="true"></span>
        <span><code>mosatest</code> をバックグラウンド実行しています...</span>
      </div>

      <div
        :if={@test_error}
        id="test-error-alert"
        role="alert"
        class="alert alert-error text-sm"
      >
        <span>{@test_error}</span>
      </div>

      <div
        :if={@test_status == :idle and is_nil(@test_result) and is_nil(@test_error)}
        id="test-empty-state"
        class="space-y-2 text-base-content/70"
      >
        <p>
          「テスト実行」を押すと、<code>mosatest</code>
          で <code>test(Name, Goal, Expected).</code>
          を実行した結果がここに一覧表示されます。
        </p>
        <p class="font-mono text-xs text-base-content/60">
          例: test(sample, grandparent(alice, charlie), true).
        </p>
      </div>

      <div :if={@test_result} id="test-result-container" class="space-y-3">
        <div
          id="test-result-summary"
          role="status"
          class="flex flex-wrap items-center gap-2 rounded-box border border-base-300 bg-base-200/70 p-3"
        >
          <span
            id="test-result-status-badge"
            class={["badge badge-sm", test_status_badge_class(@test_result.status)]}
          >
            {test_status_label(@test_result.status, @test_result)}
          </span>
          <span class="font-semibold">{@test_result.summary}</span>
          <span class="text-xs text-base-content/60">
            （{@test_result.duration_ms} ms）
          </span>
        </div>

        <ul :if={@test_result.failures != []} id="test-failure-list" class="space-y-2">
          <li
            :for={failure <- @test_result.failures}
            id={"test-failure-entry-#{failure.index}"}
            class="rounded-box border border-error/40 bg-error/10 p-3 text-error"
          >
            <p class="mb-1 text-xs font-semibold opacity-80">
              #{failure.index} — {failure.file}
            </p>
            <p class="font-mono text-xs whitespace-pre-wrap break-words">
              {failure.detail}
            </p>
          </li>
        </ul>

        <div
          :if={@test_result.status == :no_tests}
          id="test-no-tests-guide"
          class="rounded-box border border-warning/40 bg-warning/10 p-3 text-xs space-y-1"
        >
          <p class="font-semibold">テスト定義の例（<code>test/3</code>）</p>
          <p>
            期待値（<code>Expected</code>）には <code>true</code>
            / <code>fail</code>
            / <code>solutions([...])</code>
            / <code>error(...)</code>
            などを指定できます。
          </p>
          <p class="font-mono">
            test(sample, grandparent(alice, charlie), true).
          </p>
        </div>

        <div
          :if={@test_result.stdout != ""}
          id="test-stdout-section"
          class="rounded-box border border-base-300 bg-base-200/50 p-3 space-y-1"
        >
          <h3 class="text-xs font-semibold text-base-content/70">標準出力</h3>
          <pre
            id="test-stdout-body"
            class="overflow-x-auto whitespace-pre-wrap break-words font-mono text-xs"
          >{@test_result.stdout}</pre>
        </div>

        <div
          :if={@test_result.unmatched_stderr != ""}
          id="test-stderr-section"
          class="rounded-box border border-error/40 bg-error/10 p-3 space-y-1 text-error"
        >
          <h3 class="text-xs font-semibold opacity-80">標準エラー出力</h3>
          <pre
            id="test-stderr-body"
            class="overflow-x-auto whitespace-pre-wrap break-words font-mono text-xs"
          >{@test_result.unmatched_stderr}</pre>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  対話デバッガのステップ操作バー・ゴールスタック・トレース履歴・出力を表示するタブパネルを描画する。
  """
  attr :active_tab, :atom, required: true
  attr :debug_phase, :atom, required: true
  attr :debug_busy?, :boolean, required: true
  attr :debug_query, :string, default: nil
  attr :debug_entries, :list, required: true
  attr :debug_total_steps, :integer, required: true
  attr :debug_goal_stack, :list, required: true
  attr :debug_output_lines, :list, required: true
  attr :debug_error, :string, default: nil
  attr :max_trace_entries, :integer, required: true
  attr :panel_hook, :string, required: true

  def debugger_panel(assigns) do
    ~H"""
    <div
      id="debug-panel"
      phx-hook={@panel_hook}
      role="tabpanel"
      tabindex="0"
      aria-labelledby="tab-debug"
      aria-busy={to_string(@debug_busy?)}
      hidden={@active_tab != :debug}
      class={[
        "flex-1 min-h-0 overflow-y-auto p-4 text-sm space-y-3 focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary/50",
        @active_tab != :debug && "hidden"
      ]}
    >
      <div
        id="debug-controls"
        class="space-y-2 rounded-box border border-base-300 bg-base-200/70 p-3"
      >
        <div class="flex flex-wrap items-center gap-2">
          <span
            id="debug-status-badge"
            class={["badge badge-sm", debug_badge_class(@debug_phase, @debug_busy?)]}
          >
            {debug_status_label(@debug_phase, @debug_busy?)}
          </span>
          <span
            :if={@debug_query}
            id="debug-current-query"
            class="font-mono text-xs opacity-80"
          >
            ?- {@debug_query}
          </span>
          <span
            :if={@debug_busy?}
            id="debug-running-spinner"
            class="loading loading-spinner loading-xs text-info"
            aria-hidden="true"
          ></span>
        </div>

        <div :if={@debug_phase == :paused} class="flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            id="debug-step-creep"
            phx-click="debug_step"
            phx-value-command="creep"
            disabled={@debug_busy?}
            class="btn btn-primary btn-xs min-h-11 sm:min-h-8"
          >
            ステップ (c)
          </button>
          <button
            type="button"
            id="debug-step-skip"
            phx-click="debug_step"
            phx-value-command="skip"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            スキップ (s)
          </button>
          <button
            type="button"
            id="debug-step-leap"
            phx-click="debug_step"
            phx-value-command="leap"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            リープ (l)
          </button>
          <button
            type="button"
            id="debug-step-retry"
            phx-click="debug_step"
            phx-value-command="retry"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            リトライ (r)
          </button>
          <button
            type="button"
            id="debug-step-fail"
            phx-click="debug_step"
            phx-value-command="fail"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            強制失敗 (f)
          </button>
          <button
            type="button"
            id="debug-step-goals"
            phx-click="debug_step"
            phx-value-command="goals"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            スタック (g)
          </button>
          <button
            type="button"
            id="debug-step-write"
            phx-click="debug_step"
            phx-value-command="write"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            展開 (w)
          </button>
          <button
            type="button"
            id="debug-step-nodebug"
            phx-click="debug_step"
            phx-value-command="nodebug"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            続行 (n)
          </button>
          <button
            type="button"
            id="debug-step-abort"
            phx-click="debug_step"
            phx-value-command="abort"
            disabled={@debug_busy?}
            class="btn btn-warning btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            中断 (a)
          </button>
        </div>

        <div
          :if={@debug_phase == :awaiting_choice}
          class="flex flex-wrap items-center gap-1.5"
        >
          <button
            type="button"
            id="debug-step-next-solution"
            phx-click="debug_step"
            phx-value-command="next_solution"
            disabled={@debug_busy?}
            class="btn btn-primary btn-xs min-h-11 sm:min-h-8"
          >
            次の解 (;)
          </button>
          <button
            type="button"
            id="debug-step-accept-solution"
            phx-click="debug_step"
            phx-value-command="accept_solution"
            disabled={@debug_busy?}
            class="btn btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            解を確定 (Enter)
          </button>
          <button
            type="button"
            id="debug-step-abort"
            phx-click="debug_step"
            phx-value-command="abort"
            disabled={@debug_busy?}
            class="btn btn-warning btn-outline btn-xs min-h-11 sm:min-h-8"
          >
            中断 (a)
          </button>
        </div>
      </div>

      <div
        :if={@debug_error}
        id="debug-error-alert"
        role="alert"
        class="alert alert-error text-sm"
      >
        <span>{@debug_error}</span>
      </div>

      <div
        :if={
          @debug_phase == :idle and not @debug_busy? and @debug_entries == [] and
            @debug_output_lines == [] and is_nil(@debug_error)
        }
        id="debug-empty-state"
        class="space-y-2 text-base-content/70"
      >
        <p>
          「ステップデバッグ開始」を押すと、<code>mosa</code> のトレース実行履歴（Call / Exit / Redo / Fail / Exception）を
          1 ステップずつ確認できます。
        </p>
      </div>

      <div
        :if={@debug_goal_stack != []}
        id="debug-goal-stack"
        class="rounded-box border border-info/40 bg-info/10 p-3 space-y-1.5"
      >
        <h3 class="text-xs font-semibold text-info">ゴールスタック（開いているゴール）</h3>
        <ul class="space-y-1 font-mono text-xs">
          <li
            :for={frame <- @debug_goal_stack}
            class="flex items-baseline gap-2 break-all"
          >
            <span class="badge badge-ghost badge-xs">({frame.depth})</span>
            <span>{frame.goal}</span>
          </li>
        </ul>
      </div>

      <div :if={@debug_entries != []} class="space-y-2">
        <div class="flex items-center justify-between text-xs text-base-content/70">
          <span>トレース履歴（合計 {@debug_total_steps} ステップ）</span>
          <span :if={@debug_total_steps > @max_trace_entries}>
            最新 {@max_trace_entries} 件を表示中
          </span>
        </div>

        <ul id="debug-trace-list" class="space-y-1.5 font-mono text-xs">
          <li
            :for={entry <- @debug_entries}
            id={"debug-trace-entry-#{entry.step}"}
            data-current={to_string(@debug_phase == :paused and entry.step == @debug_total_steps)}
            style={"padding-left: #{min(max(entry.depth - 1, 0), 8) * 12 + 8}px"}
            class={[
              "flex flex-wrap items-center gap-2 rounded-box border border-base-300 bg-base-200/40 py-1.5 pr-3",
              (@debug_phase == :paused and entry.step == @debug_total_steps) &&
                "ring-1 ring-primary bg-primary/10 border-primary/50"
            ]}
          >
            <span class="text-base-content/50">#{entry.step}</span>
            <span class={["badge badge-xs", debug_port_badge_class(entry.port)]}>
              {TraceParser.port_label_ja(entry.port)} ({TraceParser.port_label(entry.port)})
            </span>
            <span class="text-base-content/70">({entry.depth})</span>
            <span class="break-all">{entry.goal}</span>
          </li>
        </ul>
      </div>

      <div
        :if={@debug_output_lines != []}
        id="debug-output-section"
        class="rounded-box border border-base-300 bg-base-200/50 p-3 space-y-1"
      >
        <h3 class="text-xs font-semibold text-base-content/70">出力・結果</h3>
        <pre
          id="debug-output-body"
          class="overflow-x-auto whitespace-pre-wrap break-words font-mono text-xs"
        >{Enum.join(@debug_output_lines, "\n")}</pre>
      </div>
    </div>
    """
  end

  @doc """
  `mosac` ネイティブビルドのオプション入力・実行状況・成果物ダウンロード・診断一覧を表示するタブパネルを描画する。
  """
  attr :active_tab, :atom, required: true
  attr :build_form, Phoenix.HTML.Form, required: true
  attr :initial_code, :string, required: true
  attr :build_status, :atom, required: true
  attr :build_result, :map, default: nil
  attr :build_error, :string, default: nil

  def build_panel(assigns) do
    ~H"""
    <div
      id="build-panel"
      role="tabpanel"
      tabindex="0"
      aria-labelledby="tab-build"
      aria-busy={to_string(@build_status == :running)}
      hidden={@active_tab != :build}
      class={[
        "flex-1 min-h-0 overflow-y-auto p-4 text-sm space-y-3 focus:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-primary/50",
        @active_tab != :build && "hidden"
      ]}
    >
      <.form
        for={@build_form}
        id="build-form"
        phx-submit="run_build"
        class="space-y-3 rounded-box border border-base-300 bg-base-200/70 p-3"
      >
        <input
          type="hidden"
          id="build-code"
          name={@build_form[:code].name}
          value={@initial_code}
          phx-update="ignore"
        />

        <div class="flex flex-col gap-2 sm:flex-row sm:items-end">
          <div class="flex-1 space-y-1">
            <label
              for="build-output-name"
              class="text-xs font-semibold text-base-content/80"
            >
              出力ファイル名（<code>-o</code>）
            </label>
            <input
              type="text"
              id="build-output-name"
              name={@build_form[:output_name].name}
              value={@build_form[:output_name].value}
              maxlength="64"
              autocomplete="off"
              autocorrect="off"
              autocapitalize="none"
              spellcheck="false"
              placeholder="例: main / 二乗アプリ"
              class="input input-bordered input-sm w-full font-mono text-sm"
            />
          </div>

          <div class="flex flex-wrap items-center gap-2">
            <button
              type="submit"
              id="run-build-button"
              disabled={@build_status == :running}
              aria-busy={to_string(@build_status == :running)}
              class="btn btn-primary btn-sm min-h-11 sm:min-h-9"
            >
              {if @build_status == :running, do: "ビルド中...", else: "ビルド実行"}
            </button>

            <button
              :if={@build_status == :running}
              type="button"
              id="cancel-build-button"
              phx-click="cancel_build"
              class="btn btn-outline btn-warning btn-sm min-h-11 sm:min-h-9"
            >
              ビルド中断
            </button>
          </div>
        </div>

        <div class="flex flex-wrap items-center gap-4 text-xs">
          <label class="inline-flex cursor-pointer items-center gap-1.5 min-h-8">
            <input type="hidden" name={@build_form[:interactive].name} value="false" />
            <input
              type="checkbox"
              id="build-option-interactive"
              name={@build_form[:interactive].name}
              value="true"
              checked={@build_form[:interactive].value in [true, "true"]}
              class="checkbox checkbox-xs checkbox-primary"
            />
            <span>対話モード（<code>--interactive</code>）</span>
          </label>

          <label class="inline-flex cursor-pointer items-center gap-1.5 min-h-8">
            <input type="hidden" name={@build_form[:debug].name} value="false" />
            <input
              type="checkbox"
              id="build-option-debug"
              name={@build_form[:debug].name}
              value="true"
              checked={@build_form[:debug].value in [true, "true"]}
              class="checkbox checkbox-xs checkbox-primary"
            />
            <span>デバッグ情報（<code>--debug</code>）</span>
          </label>

          <label class="inline-flex cursor-pointer items-center gap-1.5 min-h-8">
            <input type="hidden" name={@build_form[:verbose].name} value="false" />
            <input
              type="checkbox"
              id="build-option-verbose"
              name={@build_form[:verbose].name}
              value="true"
              checked={@build_form[:verbose].value in [true, "true"]}
              class="checkbox checkbox-xs checkbox-primary"
            />
            <span>詳細ログ（<code>--verbose</code>）</span>
          </label>
        </div>
      </.form>

      <div
        :if={@build_status == :running}
        id="build-running-indicator"
        role="status"
        class="flex items-center gap-2 rounded-box border border-info/40 bg-info/10 p-3 text-info"
      >
        <span class="loading loading-spinner loading-xs" aria-hidden="true"></span>
        <span><code>mosac</code> でネイティブ実行ファイルをビルドしています...</span>
      </div>

      <div
        :if={@build_error}
        id="build-error-alert"
        role="alert"
        class="alert alert-error text-sm"
      >
        <span>{@build_error}</span>
      </div>

      <div
        :if={@build_status == :idle and is_nil(@build_result) and is_nil(@build_error)}
        id="build-empty-state"
        class="space-y-2 text-base-content/70"
      >
        <p>
          「ビルド実行」を押すと、<code>mosac</code> でエディタ上のコードをネイティブ実行ファイルへコンパイルします。
        </p>
        <p class="font-mono text-xs text-base-content/60">
          例: :- initialization(main, main). main :- write('Hello'), nl. または --interactive を有効にしてビルド
        </p>
      </div>

      <div :if={@build_result} id="build-result-container" class="space-y-3">
        <div
          id="build-result-summary"
          role="status"
          class="flex flex-wrap items-center gap-2 rounded-box border border-base-300 bg-base-200/70 p-3"
        >
          <span
            id="build-result-status-badge"
            class={["badge badge-sm", build_status_badge_class(@build_result.status)]}
          >
            {build_status_label(@build_result.status, @build_result)}
          </span>
          <span class="font-semibold">{@build_result.summary}</span>
          <span class="text-xs text-base-content/60">
            （{@build_result.duration_ms} ms）
          </span>
        </div>

        <div
          :if={@build_result.status == :succeeded and is_binary(@build_result.artifact_token)}
          id="build-artifact-card"
          class="space-y-2 rounded-box border border-success/40 bg-success/10 p-3"
        >
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="space-y-0.5">
              <p class="text-xs font-semibold">
                生成ファイル: <span class="font-mono">{@build_result.output_name}</span>
                <span
                  :if={is_integer(@build_result.artifact_size)}
                  class="text-base-content/70"
                >
                  （{format_byte_size(@build_result.artifact_size)}）
                </span>
              </p>
              <p
                :if={is_binary(@build_result.artifact_sha256)}
                class="text-xs text-base-content/70"
              >
                SHA-256:
                <code id="build-artifact-sha256" class="break-all">{@build_result.artifact_sha256}</code>
              </p>
            </div>

            <a
              id="download-artifact-link"
              href={~p"/builds/#{@build_result.artifact_token}/download"}
              download={@build_result.output_name}
              class="btn btn-success btn-sm min-h-11 sm:min-h-9"
            >
              実行ファイルをダウンロード
            </a>
          </div>

          <p class="text-xs text-base-content/70">
            ダウンロード後は必要に応じて <code>chmod +x</code> を付与して実行できます（成果物はタブ終了または 10 分で自動削除されます）。
          </p>
        </div>

        <ul
          :if={@build_result.diagnostics != []}
          id="build-diagnostic-list"
          class="space-y-2"
        >
          <li
            :for={diag <- @build_result.diagnostics}
            id={"build-diagnostic-entry-#{diag.index}"}
            class="rounded-box border border-error/40 bg-error/10 p-3 text-error"
          >
            <p class="mb-1 text-xs font-semibold opacity-80">
              #{diag.index} — {diag.file}
            </p>
            <p class="font-mono text-xs whitespace-pre-wrap break-words">
              {diag.detail}
            </p>
          </li>
        </ul>

        <div
          :if={@build_result.stdout != ""}
          id="build-stdout-section"
          class="rounded-box border border-base-300 bg-base-200/50 p-3 space-y-1"
        >
          <h3 class="text-xs font-semibold text-base-content/70">標準出力</h3>
          <pre
            id="build-stdout-body"
            class="overflow-x-auto whitespace-pre-wrap break-words font-mono text-xs"
          >{@build_result.stdout}</pre>
        </div>

        <div
          :if={@build_result.unmatched_stderr != ""}
          id="build-stderr-section"
          class={[
            "rounded-box border p-3 space-y-1",
            if(@build_result.status == :succeeded,
              do: "border-base-300 bg-base-200/50",
              else: "border-error/40 bg-error/10 text-error"
            )
          ]}
        >
          <h3 class="text-xs font-semibold opacity-80">標準エラー出力</h3>
          <pre
            id="build-stderr-body"
            class="overflow-x-auto whitespace-pre-wrap break-words font-mono text-xs"
          >{@build_result.unmatched_stderr}</pre>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  バイト数を人間が読みやすい単位（B / KB / MB）へ整形する。
  """
  def format_byte_size(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  def format_byte_size(bytes) when is_integer(bytes) and bytes < 1_048_576 do
    "#{:erlang.float_to_binary(bytes / 1024, decimals: 1)} KB"
  end

  def format_byte_size(bytes) when is_integer(bytes) do
    "#{:erlang.float_to_binary(bytes / 1_048_576, decimals: 2)} MB"
  end

  # テスト実行ステータス表示用ラベルとバッジスタイルを返す
  defp test_status_label(:idle, _result), do: "未実行"
  defp test_status_label(:running, _result), do: "実行中..."
  defp test_status_label(:passed, _result), do: "合格"
  defp test_status_label(:failed, %{failure_count: count}), do: "失敗 (#{count}件)"
  defp test_status_label(:failed, _result), do: "失敗"
  defp test_status_label(:no_tests, _result), do: "テストなし"
  defp test_status_label(:error, _result), do: "エラー"

  defp test_status_badge_class(:idle), do: "badge-ghost"
  defp test_status_badge_class(:running), do: "badge-info"
  defp test_status_badge_class(:passed), do: "badge-success"
  defp test_status_badge_class(:failed), do: "badge-error"
  defp test_status_badge_class(:no_tests), do: "badge-warning"
  defp test_status_badge_class(:error), do: "badge-error"

  # デバッガのフェーズおよび実行中フラグに応じた表示ラベルとバッジスタイルを返す
  defp debug_status_label(_phase, true), do: "実行中..."
  defp debug_status_label(:idle, false), do: "待機中"
  defp debug_status_label(:paused, false), do: "一時停止"
  defp debug_status_label(:awaiting_choice, false), do: "次解待機"
  defp debug_status_label(:completed, false), do: "完了"
  defp debug_status_label(:aborted, false), do: "中断"
  defp debug_status_label(:error, false), do: "エラー"

  defp debug_badge_class(_phase, true), do: "badge-info"
  defp debug_badge_class(:idle, false), do: "badge-ghost"
  defp debug_badge_class(:paused, false), do: "badge-warning"
  defp debug_badge_class(:awaiting_choice, false), do: "badge-info"
  defp debug_badge_class(:completed, false), do: "badge-success"
  defp debug_badge_class(:aborted, false), do: "badge-warning"
  defp debug_badge_class(:error, false), do: "badge-error"

  # ビルドステータス表示用ラベルとバッジスタイルを返す
  defp build_tab_badge_status(status, error) when status != :running and not is_nil(error),
    do: :error

  defp build_tab_badge_status(status, _error), do: status

  defp build_status_label(:idle, _result), do: "未実行"
  defp build_status_label(:running, _result), do: "ビルド中..."
  defp build_status_label(:succeeded, _result), do: "成功"

  defp build_status_label(:failed, %{diagnostic_count: count}) when count > 0,
    do: "失敗 (#{count}件)"

  defp build_status_label(:failed, _result), do: "失敗"
  defp build_status_label(:error, _result), do: "エラー"

  defp build_status_badge_class(:idle), do: "badge-ghost"
  defp build_status_badge_class(:running), do: "badge-info"
  defp build_status_badge_class(:succeeded), do: "badge-success"
  defp build_status_badge_class(:failed), do: "badge-error"
  defp build_status_badge_class(:error), do: "badge-error"

  # セッションステータス表示用ラベルとバッジスタイルを返す
  defp status_label(:idle), do: "待機中"
  defp status_label(:running), do: "実行中..."
  defp status_label(:error), do: "エラー"

  defp status_badge_class(:idle), do: "badge-ghost"
  defp status_badge_class(:running), do: "badge-info"
  defp status_badge_class(:error), do: "badge-error"

  # デバッガポート種別に応じたバッジスタイルを返す
  defp debug_port_badge_class(:call), do: "badge-info"
  defp debug_port_badge_class(:exit), do: "badge-success"
  defp debug_port_badge_class(:redo), do: "badge-warning"
  defp debug_port_badge_class(:fail), do: "badge-error"
  defp debug_port_badge_class(:exception), do: "badge-error"
end
