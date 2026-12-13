import test from "node:test"
import assert from "node:assert/strict"

import {
  DEFAULT_MAX_HISTORY_ENTRIES,
  DEFAULT_QUERY_HISTORY_STORAGE_KEY,
  appendQueryHistoryEntry,
  attachEditorShortcuts,
  createQueryHistory,
  getHistoryNavigationDirection,
  initEditorShortcuts,
  isImeComposingEvent,
  isPlainEnterKeyEvent,
  isQuerySubmissionDisabled,
  isRunShortcutKeyEvent,
  resetEditorShortcutsState,
  sanitizeHistoryEntries,
  submitQueryForm,
} from "../../assets/js/editor_shortcuts.js"

function createMemoryStorage(initial = {}) {
  const store = new Map(Object.entries(initial))
  return {
    getItem(key) {
      return store.has(key) ? store.get(key) : null
    },
    setItem(key, value) {
      store.set(key, String(value))
    },
    removeItem(key) {
      store.delete(key)
    },
    dump() {
      return Object.fromEntries(store.entries())
    },
  }
}

function createFakeEventTarget() {
  const listeners = new Map()
  return {
    addEventListener(type, handler, options) {
      const capture = typeof options === "boolean" ? options : Boolean(options?.capture)
      const list = listeners.get(type) || []
      list.push({ handler, capture })
      listeners.set(type, list)
    },
    removeEventListener(type, handler, options) {
      const capture = typeof options === "boolean" ? options : Boolean(options?.capture)
      const list = listeners.get(type) || []
      listeners.set(
        type,
        list.filter((entry) => !(entry.handler === handler && entry.capture === capture))
      )
    },
    dispatchEvent(event) {
      const list = [...(listeners.get(event.type) || [])]
      for (const { handler } of list) {
        handler(event)
      }
      return !event.defaultPrevented
    },
    listenerCount(type) {
      return (listeners.get(type) || []).length
    },
  }
}

function createFakeEvent(type, props = {}) {
  let defaultPrevented = false
  let propagationStopped = false
  let immediatePropagationStopped = false
  return {
    type,
    ...props,
    get defaultPrevented() {
      return defaultPrevented
    },
    get propagationStopped() {
      return propagationStopped
    },
    get immediatePropagationStopped() {
      return immediatePropagationStopped
    },
    preventDefault() {
      defaultPrevented = true
    },
    stopPropagation() {
      propagationStopped = true
    },
    stopImmediatePropagation() {
      immediatePropagationStopped = true
    },
  }
}

function createFakeDom({
  queryValue = "grandparent(alice, Who).",
  codeValue = "initial.",
  buttonDisabled = false,
  ariaBusy = "false",
  supportRequestSubmit = true,
} = {}) {
  const docTarget = createFakeEventTarget()
  const submittedCalls = []

  const codeInput = {
    id: "prolog-code",
    value: codeValue,
  }

  const queryInput = {
    id: "prolog-query",
    value: queryValue,
    selectionStart: 0,
    selectionEnd: 0,
    setSelectionRange(start, end) {
      this.selectionStart = start
      this.selectionEnd = end
    },
  }

  const runButton = {
    id: "run-query-button",
    disabled: buttonDisabled,
    getAttribute(name) {
      if (name === "aria-busy") return ariaBusy
      return null
    },
    setAriaBusy(val) {
      ariaBusy = val
    },
  }

  const form = {
    id: "query-form",
    contains(el) {
      return el === runButton || el === queryInput || el === codeInput
    },
    dispatchEvent(event) {
      const submitEvent = { ...event, target: form }
      submittedCalls.push({ via: "dispatchEvent", submitter: null })
      return docTarget.dispatchEvent(submitEvent)
    },
  }

  if (supportRequestSubmit) {
    form.requestSubmit = (submitter = null) => {
      submittedCalls.push({ via: "requestSubmit", submitter })
      const submitEvent = createFakeEvent("submit", { target: form })
      docTarget.dispatchEvent(submitEvent)
    }
  }

  const elements = new Map([
    ["query-form", form],
    ["start-debug-button", { disabled: false }],
    ["prolog-query", queryInput],
    ["run-query-button", runButton],
    ["prolog-code", codeInput],
  ])

  const doc = {
    ...docTarget,
    getElementById(id) {
      return elements.get(id) || null
    },
  }

  return { doc, form, queryInput, runButton, codeInput, submittedCalls }
}

function createFakeMonacoEditor(initialCode = "parent(alice, bob).") {
  let code = initialCode
  let hasModel = true
  let keyDownListeners = []
  let disposeListeners = []
  let disposeCount = 0
  return {
    getModel() {
      return hasModel ? {} : null
    },
    getValue() {
      return hasModel ? code : ""
    },
    setValue(nextCode) {
      code = nextCode
    },
    onKeyDown(callback) {
      keyDownListeners.push(callback)
      let disposed = false
      return {
        dispose() {
          if (disposed) return
          disposed = true
          disposeCount += 1
          keyDownListeners = keyDownListeners.filter((cb) => cb !== callback)
        },
      }
    },
    onDidDispose(callback) {
      disposeListeners.push(callback)
      return {
        dispose() {
          disposeListeners = disposeListeners.filter((cb) => cb !== callback)
        },
      }
    },
    disposeEditor() {
      hasModel = false
      for (const listener of [...disposeListeners]) {
        listener()
      }
    },
    triggerKeyDown(event) {
      for (const listener of [...keyDownListeners]) {
        listener(event)
      }
    },
    listenerCount() {
      return keyDownListeners.length
    },
    getDisposeCount() {
      return disposeCount
    },
  }
}

test("isImeComposingEvent は isComposing / keyCode 229 / Process / 変換確定直後を検知する", () => {
  assert.equal(isImeComposingEvent(null), false)
  assert.equal(isImeComposingEvent({ key: "Enter", isComposing: false, keyCode: 13 }), false)
  assert.equal(isImeComposingEvent({ key: "Enter", isComposing: true, keyCode: 13 }), true)
  assert.equal(isImeComposingEvent({ key: "Enter", isComposing: false, keyCode: 229 }), true)
  assert.equal(isImeComposingEvent({ key: "Enter", which: 229 }), true)
  assert.equal(isImeComposingEvent({ key: "Process" }), true)
  assert.equal(
    isImeComposingEvent({ browserEvent: { key: "Enter", isComposing: true } }),
    true
  )
  assert.equal(isImeComposingEvent({ key: "Enter" }, { isComposing: true }), true)
  assert.equal(
    isImeComposingEvent(
      { key: "Enter" },
      { lastCompositionEndAt: 1000, now: () => 1020, guardMs: 50 }
    ),
    true
  )
  assert.equal(
    isImeComposingEvent(
      { key: "Enter" },
      { lastCompositionEndAt: 1000, now: () => 1100, guardMs: 50 }
    ),
    false
  )
})

test("isRunShortcutKeyEvent は Cmd+Enter / Ctrl+Enter のみを検知し Shift/Alt や IME 変換中を除外する", () => {
  assert.equal(isRunShortcutKeyEvent({ key: "Enter", metaKey: true }), true)
  assert.equal(isRunShortcutKeyEvent({ key: "Enter", ctrlKey: true }), true)
  assert.equal(isRunShortcutKeyEvent({ code: "NumpadEnter", ctrlKey: true }), true)

  // Monaco IKeyboardEvent 形式（browserEvent を内包）
  assert.equal(
    isRunShortcutKeyEvent(
      {
        keyCode: 3,
        ctrlKey: true,
        browserEvent: { key: "Enter", ctrlKey: true, isComposing: false },
      },
      { monacoEnterKeyCode: 3 }
    ),
    true
  )

  // 修飾なし・余分な修飾キー付き・別キーは除外
  assert.equal(isRunShortcutKeyEvent({ key: "Enter" }), false)
  assert.equal(isRunShortcutKeyEvent({ key: "Enter", metaKey: true, shiftKey: true }), false)
  assert.equal(isRunShortcutKeyEvent({ key: "Enter", ctrlKey: true, altKey: true }), false)
  assert.equal(isRunShortcutKeyEvent({ key: "a", metaKey: true }), false)

  // IME 変換中は除外
  assert.equal(
    isRunShortcutKeyEvent({ key: "Enter", metaKey: true, isComposing: true }),
    false
  )
  assert.equal(
    isRunShortcutKeyEvent({ key: "Enter", ctrlKey: true, keyCode: 229 }),
    false
  )
})

test("isPlainEnterKeyEvent は修飾キーなしの Enter のみを検知する", () => {
  assert.equal(isPlainEnterKeyEvent({ key: "Enter" }), true)
  assert.equal(isPlainEnterKeyEvent({ code: "NumpadEnter" }), true)
  assert.equal(isPlainEnterKeyEvent({ key: "Enter", shiftKey: true }), false)
  assert.equal(isPlainEnterKeyEvent({ key: "Enter", metaKey: true }), false)
  assert.equal(isPlainEnterKeyEvent({ key: "ArrowUp" }), false)
})

test("getHistoryNavigationDirection は修飾なしの ArrowUp/ArrowDown のみ返し IME 中は抑止する", () => {
  assert.equal(getHistoryNavigationDirection({ key: "ArrowUp" }), "up")
  assert.equal(getHistoryNavigationDirection({ key: "ArrowDown" }), "down")
  assert.equal(getHistoryNavigationDirection({ key: "ArrowUp", shiftKey: true }), null)
  assert.equal(getHistoryNavigationDirection({ key: "ArrowDown", altKey: true }), null)
  assert.equal(getHistoryNavigationDirection({ key: "ArrowUp", metaKey: true }), null)
  assert.equal(getHistoryNavigationDirection({ key: "ArrowUp", ctrlKey: true }), null)
  assert.equal(getHistoryNavigationDirection({ key: "ArrowUp", isComposing: true }), null)
  assert.equal(getHistoryNavigationDirection({ key: "ArrowUp", keyCode: 229 }), null)
  assert.equal(getHistoryNavigationDirection({ key: "Enter" }), null)
})

test("appendQueryHistoryEntry と sanitizeHistoryEntries は空白除去・連続重複排除・上限50件を守る", () => {
  let history = []
  history = appendQueryHistoryEntry(history, "  parent(alice, X).  ")
  assert.deepEqual(history, ["parent(alice, X)."])

  // 連続重複は追加しない
  history = appendQueryHistoryEntry(history, "parent(alice, X).")
  assert.deepEqual(history, ["parent(alice, X)."])

  // 空や空白のみは無視
  history = appendQueryHistoryEntry(history, "   ")
  assert.deepEqual(history, ["parent(alice, X)."])

  // 別クエリを挟めば再実行分も追加される
  history = appendQueryHistoryEntry(history, "X = 1.")
  history = appendQueryHistoryEntry(history, "parent(alice, X).")
  assert.deepEqual(history, ["parent(alice, X).", "X = 1.", "parent(alice, X)."])

  // 上限 50 件超過時は古い項目から破棄される
  let many = []
  for (let i = 1; i <= DEFAULT_MAX_HISTORY_ENTRIES + 5; i += 1) {
    many = appendQueryHistoryEntry(many, `q(${i}).`)
  }
  assert.equal(many.length, DEFAULT_MAX_HISTORY_ENTRIES)
  assert.equal(many[0], "q(6).")
  assert.equal(many[many.length - 1], "q(55).")

  // 最大文字数超過は無視
  const tooLong = appendQueryHistoryEntry([], "a".repeat(5000), { maxQueryLength: 10 })
  assert.deepEqual(tooLong, [])

  // 破損データのサニタイズ
  const sanitized = sanitizeHistoryEntries([
    123,
    null,
    "  ",
    "a.",
    "a.",
    "  b. ",
    "x".repeat(20),
    "c.",
  ], { maxEntries: 2, maxQueryLength: 10 })
  assert.deepEqual(sanitized, ["b.", "c."])
})

test("createQueryHistory は履歴移動・ドラフト復元・編集時リセット・sessionStorage 永続化を行う", () => {
  const storage = createMemoryStorage()
  const history = createQueryHistory({ storage })

  history.record("first(X).")
  history.record("second(Y).")
  history.record("second(Y).")

  assert.deepEqual(history.getEntries(), ["first(X).", "second(Y)."])
  assert.deepEqual(
    JSON.parse(storage.getItem(DEFAULT_QUERY_HISTORY_STORAGE_KEY)),
    ["first(X).", "second(Y)."]
  )

  // ドラフト入力中に ↑ を押すと最新履歴へ移動し、ドラフトを退避する
  assert.deepEqual(history.navigateUp("draft_query("), {
    changed: true,
    value: "second(Y).",
  })
  assert.equal(history.isNavigating(), true)

  // さらに ↑ で古い履歴へ
  assert.deepEqual(history.navigateUp("second(Y)."), {
    changed: true,
    value: "first(X).",
  })

  // 最古で ↑ を押しても移動しない
  assert.deepEqual(history.navigateUp("first(X)."), {
    changed: false,
    value: "first(X).",
  })

  // ↓ で新しい履歴へ戻る
  assert.deepEqual(history.navigateDown("first(X)."), {
    changed: true,
    value: "second(Y).",
  })

  // 最新からさらに ↓ でドラフトを復元しナビゲーション終了
  assert.deepEqual(history.navigateDown("second(Y)."), {
    changed: true,
    value: "draft_query(",
  })
  assert.equal(history.isNavigating(), false)

  // ナビゲーション外で ↓ を押しても変化しない
  assert.deepEqual(history.navigateDown("draft_query("), {
    changed: false,
    value: "draft_query(",
  })

  // 履歴閲覧中に編集したら resetNavigation() で状態を解除する
  history.navigateUp("typing")
  assert.equal(history.isNavigating(), true)
  history.resetNavigation()
  assert.equal(history.isNavigating(), false)

  // 別インスタンス生成時に sessionStorage から復元される
  const reloaded = createQueryHistory({ storage })
  assert.deepEqual(reloaded.getEntries(), ["first(X).", "second(Y)."])
})

test("履歴の保存・再読込で文字コードの空白を1文字だけ残し、通常の末尾空白と区別する", () => {
  const storage = createMemoryStorage()
  const history = createQueryHistory({ storage })
  const queries = ["X is 0' ", "X is 0'\u3000", "X is 0'\u00a0"]

  for (const query of queries) {
    history.record(`  ${query}  `)
    assert.equal(history.navigateUp("").value, query)
    history.record(query)
  }
  assert.deepEqual(JSON.parse(storage.getItem(DEFAULT_QUERY_HISTORY_STORAGE_KEY)), queries)

  const reloaded = createQueryHistory({ storage })
  for (const query of [...queries].reverse()) {
    assert.equal(reloaded.navigateUp("").value, query)
  }

  assert.deepEqual(sanitizeHistoryEntries(["X = '0'  ", "true. % 0'  ", "X is 0'"]), [
    "X = '0'",
    "true. % 0'",
    "X is 0'",
  ])
  assert.deepEqual(appendQueryHistoryEntry([], "X is 0' ", { maxQueryLength: 7 }), [])
})

test("createQueryHistory は sessionStorage 破損や例外発生時でも安全にフォールバックする", () => {
  const brokenJsonStorage = createMemoryStorage({
    [DEFAULT_QUERY_HISTORY_STORAGE_KEY]: "{broken json",
  })
  const h1 = createQueryHistory({ storage: brokenJsonStorage })
  assert.deepEqual(h1.getEntries(), [])

  const throwingStorage = {
    getItem() {
      throw new Error("SecurityError")
    },
    setItem() {
      throw new Error("QuotaExceededError")
    },
  }
  const h2 = createQueryHistory({ storage: throwingStorage })
  assert.deepEqual(h2.getEntries(), [])
  h2.record("ok(X).")
  assert.deepEqual(h2.getEntries(), ["ok(X)."])
})

test("submitQueryForm はコード同期と実行中ガードを行い、requestSubmit / フォールバックで送信する", () => {
  const dom = createFakeDom({ codeValue: "old.", buttonDisabled: false })
  const editor = createFakeMonacoEditor("updated_fact(alice).")

  assert.equal(isQuerySubmissionDisabled(dom.doc), false)
  const sent = submitQueryForm({ doc: dom.doc, editor })
  assert.equal(sent, true)
  assert.equal(dom.codeInput.value, "updated_fact(alice).")
  assert.equal(dom.submittedCalls.length, 1)
  assert.equal(dom.submittedCalls[0].via, "requestSubmit")
  assert.equal(dom.submittedCalls[0].submitter, dom.runButton)

  // 実行中（disabled）は送信抑止
  dom.runButton.disabled = true
  assert.equal(isQuerySubmissionDisabled(dom.doc), true)
  assert.equal(submitQueryForm({ doc: dom.doc, editor }), false)
  assert.equal(dom.submittedCalls.length, 1)

  // aria-busy="true" でも送信抑止
  dom.runButton.disabled = false
  dom.runButton.setAriaBusy("true")
  assert.equal(isQuerySubmissionDisabled(dom.doc), true)
  assert.equal(submitQueryForm({ doc: dom.doc, editor }), false)

  // requestSubmit 未対応環境では dispatchEvent フォールバック
  const fallbackDom = createFakeDom({ supportRequestSubmit: false })
  assert.equal(submitQueryForm({ doc: fallbackDom.doc, editor }), true)
  assert.equal(fallbackDom.submittedCalls[0].via, "dispatchEvent")
})

test("attachEditorShortcuts は Monaco の Cmd/Ctrl+Enter を登録し多重登録・再マウント時に安全に差し替える", () => {
  const dom = createFakeDom()
  const editor1 = createFakeMonacoEditor("rule1(a).")
  const editor2 = createFakeMonacoEditor("rule2(b).")

  const binding1 = attachEditorShortcuts(editor1, { doc: dom.doc })
  const binding1Again = attachEditorShortcuts(editor1, { doc: dom.doc })
  assert.equal(binding1, binding1Again)
  assert.equal(editor1.listenerCount(), 1)

  // Cmd+Enter で送信される
  const cmdEnter = createFakeEvent("keydown", {
    browserEvent: { key: "Enter", metaKey: true, isComposing: false },
  })
  editor1.triggerKeyDown(cmdEnter)
  assert.equal(cmdEnter.defaultPrevented, true)
  assert.equal(cmdEnter.propagationStopped, true)
  assert.equal(dom.codeInput.value, "rule1(a).")
  assert.equal(dom.submittedCalls.length, 1)

  // IME 変換中の Cmd+Enter は無視される
  const imeCmdEnter = createFakeEvent("keydown", {
    browserEvent: { key: "Enter", metaKey: true, isComposing: true },
  })
  editor1.triggerKeyDown(imeCmdEnter)
  assert.equal(imeCmdEnter.defaultPrevented, false)
  assert.equal(dom.submittedCalls.length, 1)

  // 新しい editor2 に差し替えると editor1 のリスナーは破棄される
  attachEditorShortcuts(editor2, { doc: dom.doc })
  assert.equal(editor1.listenerCount(), 0)
  assert.equal(editor1.getDisposeCount(), 1)
  assert.equal(editor2.listenerCount(), 1)

  // エディタ自体が dispose された場合、自動的にバインディングを解放し #prolog-code を空文字で破壊しないこと
  dom.codeInput.value = "preserved_initial_code."
  editor2.disposeEditor()
  assert.equal(editor2.listenerCount(), 0)
  assert.equal(submitQueryForm({ doc: dom.doc, editor: editor2 }), true)
  assert.equal(dom.codeInput.value, "preserved_initial_code.")

  resetEditorShortcutsState()
  assert.equal(editor2.listenerCount(), 0)
})

test("Monaco の IME 変換中と確定後 50 ms 以内は Cmd/Ctrl+Enter で実行しない", (t) => {
  const win = createFakeEventTarget()
  const dom = createFakeDom()
  let time = 1000
  initEditorShortcuts({ win, doc: dom.doc, now: () => time, storage: createMemoryStorage() })
  t.after(resetEditorShortcutsState)

  const editor = createFakeMonacoEditor()
  const target = { closest: (selector) => selector.includes("#prolog-editor-container") ? {} : null }
  win.dispatchEvent(createFakeEvent("lme:editor_mounted", {
    target,
    detail: { editor: { standalone_code_editor: editor } },
  }))
  const send = (modifier) => editor.triggerKeyDown(createFakeEvent("keydown", {
    browserEvent: { key: "Enter", keyCode: 13, isComposing: false, [modifier]: true },
  }))

  dom.doc.dispatchEvent(createFakeEvent("compositionstart", { target }))
  send("ctrlKey")
  assert.equal(dom.submittedCalls.length, 0)
  dom.doc.dispatchEvent(createFakeEvent("compositionend", { target }))
  time += 50
  send("metaKey")
  assert.equal(dom.submittedCalls.length, 0)
  time += 1
  send("ctrlKey")
  assert.equal(dom.submittedCalls.length, 1)

  dom.doc.dispatchEvent(createFakeEvent("compositionstart", { target }))
  dom.doc.dispatchEvent(createFakeEvent("focusout", { target }))
  send("metaKey")
  assert.equal(dom.submittedCalls.length, 2)
})

test("initEditorShortcuts はクエリ入力欄での Cmd/Ctrl+Enter・IME 抑止・履歴 ↑/↓・Monaco 連携を統合する", () => {
  resetEditorShortcutsState()

  const win = createFakeEventTarget()
  const dom = createFakeDom({ queryValue: "grandparent(alice, Who)." })
  const storage = createMemoryStorage()
  let currentTime = 1000
  const now = () => currentTime

  const controller = initEditorShortcuts({
    win,
    doc: dom.doc,
    storage,
    now,
  })
  assert.ok(controller)

  // 多重呼び出しでもシングルトンを維持しリスナーを増やさない
  const controllerAgain = initEditorShortcuts({ win, doc: dom.doc, storage, now })
  assert.equal(controllerAgain, controller)
  assert.equal(win.listenerCount("lme:editor_mounted"), 1)
  assert.equal(dom.doc.listenerCount("keydown"), 1)
  assert.equal(dom.doc.listenerCount("submit"), 1)

  // Monaco マウントイベントを模擬
  const editor = createFakeMonacoEditor("parent(alice, bob).\nparent(bob, charlie).")
  win.dispatchEvent(
    createFakeEvent("lme:editor_mounted", {
      target: {
        closest(selector) {
          return selector.includes("#prolog-editor-container") ? {} : null
        },
      },
      detail: {
        editor: {
          standalone_code_editor: editor,
          path: "main.pl",
        },
      },
    })
  )

  // 1) Monaco から Ctrl+Enter 実行 → コード同期・フォーム送信・履歴保存
  const monacoCtrlEnter = createFakeEvent("keydown", {
    browserEvent: { key: "Enter", ctrlKey: true, isComposing: false },
  })
  editor.triggerKeyDown(monacoCtrlEnter)
  assert.equal(dom.submittedCalls.length, 1)
  assert.equal(dom.codeInput.value, "parent(alice, bob).\nparent(bob, charlie).")
  assert.deepEqual(controller.history.getEntries(), ["grandparent(alice, Who)."])

  // 2) クエリ欄で別のクエリを入力し Cmd+Enter で送信
  dom.queryInput.value = "日本語(太郎)."
  const queryCmdEnter = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    metaKey: true,
    isComposing: false,
  })
  dom.doc.dispatchEvent(queryCmdEnter)
  assert.equal(queryCmdEnter.defaultPrevented, true)
  assert.equal(dom.submittedCalls.length, 2)
  assert.deepEqual(controller.history.getEntries(), [
    "grandparent(alice, Who).",
    "日本語(太郎).",
  ])

  // 3) IME 変換中および compositionend 直後の Enter は誤送信を抑止
  dom.doc.dispatchEvent(
    createFakeEvent("compositionstart", { target: dom.queryInput })
  )
  const composingEnter = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    isComposing: true,
  })
  dom.doc.dispatchEvent(composingEnter)
  assert.equal(composingEnter.defaultPrevented, true)
  assert.equal(dom.submittedCalls.length, 2)

  dom.doc.dispatchEvent(
    createFakeEvent("compositionend", { target: dom.queryInput })
  )
  currentTime += 10
  const postCompositionEnter = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    isComposing: false,
  })
  dom.doc.dispatchEvent(postCompositionEnter)
  assert.equal(postCompositionEnter.defaultPrevented, true)
  assert.equal(dom.submittedCalls.length, 2)

  // 変換確定から十分時間経過後の Enter は抑止しない（通常送信を許可）
  currentTime += 200
  const normalEnter = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    isComposing: false,
  })
  dom.doc.dispatchEvent(normalEnter)
  assert.equal(normalEnter.defaultPrevented, false)

  // 4) クエリ履歴 ↑ / ↓ とドラフト復元・キャレット末尾移動
  dom.queryInput.value = "途中入力"
  const up1 = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "ArrowUp",
  })
  dom.doc.dispatchEvent(up1)
  assert.equal(up1.defaultPrevented, true)
  assert.equal(dom.queryInput.value, "日本語(太郎).")
  assert.equal(dom.queryInput.selectionStart, "日本語(太郎).".length)

  const up2 = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "ArrowUp",
  })
  dom.doc.dispatchEvent(up2)
  assert.equal(up2.defaultPrevented, true)
  assert.equal(dom.queryInput.value, "grandparent(alice, Who).")

  const down1 = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "ArrowDown",
  })
  dom.doc.dispatchEvent(down1)
  assert.equal(down1.defaultPrevented, true)
  assert.equal(dom.queryInput.value, "日本語(太郎).")

  const down2 = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "ArrowDown",
  })
  dom.doc.dispatchEvent(down2)
  assert.equal(down2.defaultPrevented, true)
  assert.equal(dom.queryInput.value, "途中入力")

  // 5) 履歴選択後に手入力編集（input）するとナビゲーション状態がリセットされる
  dom.doc.dispatchEvent(
    createFakeEvent("keydown", { target: dom.queryInput, key: "ArrowUp" })
  )
  assert.equal(controller.history.isNavigating(), true)
  dom.queryInput.value = "日本語(花子)."
  dom.doc.dispatchEvent(
    createFakeEvent("input", { target: dom.queryInput })
  )
  assert.equal(controller.history.isNavigating(), false)

  // 6) 実行中（disabled）は Enter でも submit でも送信を抑止（伝播停止含む）し履歴も増えない
  dom.runButton.disabled = true
  const busyEnter = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
  })
  dom.doc.dispatchEvent(busyEnter)
  assert.equal(busyEnter.defaultPrevented, true)

  const busySubmit = createFakeEvent("submit", { target: dom.form })
  dom.doc.dispatchEvent(busySubmit)
  assert.equal(busySubmit.defaultPrevented, true)
  assert.equal(busySubmit.propagationStopped, true)
  assert.equal(busySubmit.immediatePropagationStopped, true)
  assert.deepEqual(controller.history.getEntries(), [
    "grandparent(alice, Who).",
    "日本語(太郎).",
  ])

  // 7) compositionend が来ないままフォーカスが外れても IME 状態が固着しない
  dom.runButton.disabled = false
  dom.doc.dispatchEvent(
    createFakeEvent("compositionstart", { target: dom.queryInput })
  )
  dom.doc.dispatchEvent(
    createFakeEvent("focusout", { target: dom.queryInput })
  )
  const enterAfterFocusOut = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    isComposing: false,
  })
  dom.doc.dispatchEvent(enterAfterFocusOut)
  assert.equal(enterAfterFocusOut.defaultPrevented, false)

  // クリーンアップ
  resetEditorShortcutsState()
  assert.equal(win.listenerCount("lme:editor_mounted"), 0)
  assert.equal(dom.doc.listenerCount("focusout"), 0)
  assert.equal(dom.doc.listenerCount("keydown"), 0)
  assert.equal(dom.doc.listenerCount("submit"), 0)
  assert.equal(editor.listenerCount(), 0)
})

test("デバッグ開始も IME 変換中やデバッグ処理中は抑止し、送信したクエリだけを履歴に残す", (t) => {
  const { doc, queryInput } = createFakeDom({ buttonDisabled: true })
  const controller = initEditorShortcuts({
    win: createFakeEventTarget(), doc, storage: createMemoryStorage(),
  })
  t.after(resetEditorShortcutsState)

  const submitDebug = () => {
    const event = createFakeEvent("submit", { target: { id: "debug-start-form" } })
    doc.dispatchEvent(event)
    return event
  }
  doc.dispatchEvent(createFakeEvent("compositionstart", { target: queryInput }))
  const composing = submitDebug()
  assert.equal(composing.defaultPrevented, true)
  assert.equal(composing.immediatePropagationStopped, true)
  doc.dispatchEvent(createFakeEvent("compositionend", { target: queryInput }))
  const button = doc.getElementById("start-debug-button")
  button.disabled = true
  assert.equal(submitDebug().defaultPrevented, true)
  assert.deepEqual(controller.history.getEntries(), [])

  // 通常実行のボタンが無効でも、デバッグは独立して開始できる。
  button.disabled = false
  queryInput.value = "親(花子, Γ)."
  assert.equal(submitDebug().defaultPrevented, false)
  assert.deepEqual(controller.history.getEntries(), [queryInput.value])
})

test("IME 変換中の submit は抑止し、compositionend 直後のクリック等による submit は許可する", (t) => {
  const win = createFakeEventTarget()
  const dom = createFakeDom({ queryValue: "先祖(太郎, Who)." })
  const storage = createMemoryStorage()
  let currentTime = 2000

  const controller = initEditorShortcuts({
    win,
    doc: dom.doc,
    storage,
    now: () => currentTime,
  })
  t.after(resetEditorShortcutsState)

  // 変換中の submit は二重防御で抑止され、履歴にも記録されない
  dom.doc.dispatchEvent(
    createFakeEvent("compositionstart", { target: dom.queryInput })
  )
  const submitWhileComposing = createFakeEvent("submit", { target: dom.form })
  dom.doc.dispatchEvent(submitWhileComposing)
  assert.equal(submitWhileComposing.defaultPrevented, true)
  assert.equal(submitWhileComposing.propagationStopped, true)
  assert.equal(submitWhileComposing.immediatePropagationStopped, true)
  assert.deepEqual(controller.history.getEntries(), [])

  // 変換中に実行ボタンを押した場合（blur → compositionend → 50ms 以内の submit）は送信を許可する
  dom.doc.dispatchEvent(
    createFakeEvent("compositionend", { target: dom.queryInput })
  )
  currentTime += 10

  // 同じ 50ms ガード時間内の keydown Enter は引き続き誤送信を抑止する
  const enterAfterCompositionEnd = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    isComposing: false,
  })
  dom.doc.dispatchEvent(enterAfterCompositionEnd)
  assert.equal(enterAfterCompositionEnd.defaultPrevented, true)

  // 一方で、実行ボタンクリック由来の submit 自体は抑止せず履歴にも保存する
  const submitAfterCompositionEnd = createFakeEvent("submit", { target: dom.form })
  dom.doc.dispatchEvent(submitAfterCompositionEnd)
  assert.equal(submitAfterCompositionEnd.defaultPrevented, false)
  assert.equal(submitAfterCompositionEnd.propagationStopped, false)
  assert.deepEqual(controller.history.getEntries(), ["先祖(太郎, Who)."])
})

test("キーのオートリピート（event.repeat）による二重送信を抑止し、履歴移動は維持する", (t) => {
  const win = createFakeEventTarget()
  const dom = createFakeDom({ queryValue: "parent(alice, Who)." })
  const storage = createMemoryStorage({
    [DEFAULT_QUERY_HISTORY_STORAGE_KEY]: JSON.stringify(["first(X).", "second(Y)."]),
  })

  initEditorShortcuts({ win, doc: dom.doc, storage })
  t.after(resetEditorShortcutsState)

  const editor = createFakeMonacoEditor("parent(alice, bob).")
  win.dispatchEvent(
    createFakeEvent("lme:editor_mounted", {
      target: {
        closest: (selector) => (selector.includes("#prolog-editor-container") ? {} : null),
      },
      detail: { editor: { standalone_code_editor: editor } },
    })
  )

  // 1) Monaco の Cmd/Ctrl+Enter 長押し（repeat: true）は改行挿入を防ぎつつ再送信しない
  const monacoRepeat = createFakeEvent("keydown", {
    browserEvent: { key: "Enter", metaKey: true, repeat: true, isComposing: false },
  })
  editor.triggerKeyDown(monacoRepeat)
  assert.equal(monacoRepeat.defaultPrevented, true)
  assert.equal(monacoRepeat.propagationStopped, true)
  assert.equal(dom.submittedCalls.length, 0)

  // 2) クエリ入力欄の Cmd/Ctrl+Enter 長押し（repeat: true）は既定動作を防ぎつつ送信しない
  const queryShortcutRepeat = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    ctrlKey: true,
    repeat: true,
    isComposing: false,
  })
  dom.doc.dispatchEvent(queryShortcutRepeat)
  assert.equal(queryShortcutRepeat.defaultPrevented, true)
  assert.equal(dom.submittedCalls.length, 0)

  // 3) クエリ入力欄の通常 Enter 長押し（repeat: true）はデフォルト送信を抑止する
  const queryPlainEnterRepeat = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "Enter",
    repeat: true,
    isComposing: false,
  })
  dom.doc.dispatchEvent(queryPlainEnterRepeat)
  assert.equal(queryPlainEnterRepeat.defaultPrevented, true)

  // 4) 履歴移動（ArrowUp / ArrowDown）は repeat: true でも連続移動できる
  const upRepeat1 = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "ArrowUp",
    repeat: true,
  })
  dom.doc.dispatchEvent(upRepeat1)
  assert.equal(upRepeat1.defaultPrevented, true)
  assert.equal(dom.queryInput.value, "second(Y).")

  const upRepeat2 = createFakeEvent("keydown", {
    target: dom.queryInput,
    key: "ArrowUp",
    repeat: true,
  })
  dom.doc.dispatchEvent(upRepeat2)
  assert.equal(upRepeat2.defaultPrevented, true)
  assert.equal(dom.queryInput.value, "first(X).")
})
