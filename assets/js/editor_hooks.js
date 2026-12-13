// 再マウント前の応答と区別するため、要求番号はフックを作り直しても引き継ぐ。
let clearSeq = 0

// 再接続で Monaco Editor が再生成されても編集中のコードを失わないよう sessionStorage へ退避・復元する
// 文字入力ごとにサーバーへ送信せず、実行時のみ隠しフィールドへ同期し、ローカル .pl 入出力とプリセット反映も担う
export const PrologEditorPersistence = {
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

// Stream で新しい出力が追加された際や出力タブへ復帰した際に出力パネルを最下部へ自動スクロールする
export const OutputAutoScroll = {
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

// トレース履歴の追記やデバッガタブ復帰時に現在停止行または最下部へ自動スクロールする
export const DebugAutoScroll = {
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

// WAI-ARIA Tabs パターンに従い、左右矢印・Home・End キーでタブ間のフォーカスと選択を切り替える
export const ResultsTabList = {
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
