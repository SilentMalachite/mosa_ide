// エディタ・クエリ入力欄のショートカット実行（Cmd/Ctrl+Enter）、
// 日本語 IME 変換中の誤送信抑止、およびクエリ履歴（↑/↓・sessionStorage 保持）を提供する。

import { isInsideCommentOrQuote } from "./prolog_completion.js"

export const DEFAULT_QUERY_HISTORY_STORAGE_KEY = "mosa_ide:query_history"
export const DEFAULT_MAX_HISTORY_ENTRIES = 50
export const DEFAULT_MAX_QUERY_LENGTH = 4096
export const DEFAULT_QUERY_FORM_ID = "query-form"
export const DEFAULT_QUERY_INPUT_ID = "prolog-query"
export const DEFAULT_RUN_BUTTON_ID = "run-query-button"
export const DEFAULT_CODE_INPUT_ID = "prolog-code"
export const COMPOSITION_END_GUARD_MS = 50

let activeEditorBinding = null
let activeController = null

function getBrowserEvent(event) {
  return event?.browserEvent || event || null
}

function isRepeatKeyEvent(event) {
  const browserEvent = getBrowserEvent(event)
  return Boolean(browserEvent?.repeat || event?.repeat)
}

function isEnterKey(event, monacoEnterKeyCode) {
  const browserEvent = getBrowserEvent(event)
  if (!browserEvent) return false

  if (browserEvent.key === "Enter" || event?.key === "Enter") {
    return true
  }
  if (
    browserEvent.code === "Enter" ||
    browserEvent.code === "NumpadEnter" ||
    event?.code === "Enter" ||
    event?.code === "NumpadEnter"
  ) {
    return true
  }
  if (
    typeof monacoEnterKeyCode === "number" &&
    event?.keyCode === monacoEnterKeyCode
  ) {
    const key = browserEvent.key
    if (!key || key === "Enter" || key === "Unidentified") {
      return true
    }
  }
  return false
}

/**
 * 日本語 IME 変換中または変換確定直後（Safari の誤送信パターン含む）かを判定する。
 */
export function isImeComposingEvent(event, options = {}) {
  if (!event) return false
  const browserEvent = getBrowserEvent(event)

  if (
    Boolean(browserEvent?.isComposing) ||
    Boolean(event.isComposing) ||
    browserEvent?.keyCode === 229 ||
    browserEvent?.which === 229 ||
    event.keyCode === 229 ||
    event.which === 229 ||
    browserEvent?.key === "Process" ||
    event.key === "Process" ||
    options.isComposing === true
  ) {
    return true
  }

  if (typeof options.lastCompositionEndAt === "number") {
    const now = typeof options.now === "function" ? options.now : Date.now
    const guardMs =
      typeof options.guardMs === "number"
        ? options.guardMs
        : COMPOSITION_END_GUARD_MS
    const elapsed = now() - options.lastCompositionEndAt
    if (elapsed >= 0 && elapsed <= guardMs) {
      return true
    }
  }

  return false
}

/**
 * Cmd+Enter（macOS）または Ctrl+Enter（Windows/Linux）の実行ショートカットかを判定する。
 * Shift / Alt 併用および IME 変換中は除外する。
 */
export function isRunShortcutKeyEvent(event, options = {}) {
  if (!event) return false
  if (isImeComposingEvent(event, options)) return false

  const browserEvent = getBrowserEvent(event)
  const hasPrimaryModifier = Boolean(
    browserEvent?.metaKey ||
      event.metaKey ||
      browserEvent?.ctrlKey ||
      event.ctrlKey
  )
  const hasExtraModifier = Boolean(
    browserEvent?.altKey ||
      event.altKey ||
      browserEvent?.shiftKey ||
      event.shiftKey
  )

  if (!hasPrimaryModifier || hasExtraModifier) return false
  return isEnterKey(event, options.monacoEnterKeyCode)
}

/**
 * 修飾キーを伴わない通常の Enter キーかを判定する。
 */
export function isPlainEnterKeyEvent(event, options = {}) {
  if (!event) return false
  const browserEvent = getBrowserEvent(event)
  const hasAnyModifier = Boolean(
    browserEvent?.metaKey ||
      event.metaKey ||
      browserEvent?.ctrlKey ||
      event.ctrlKey ||
      browserEvent?.altKey ||
      event.altKey ||
      browserEvent?.shiftKey ||
      event.shiftKey
  )

  if (hasAnyModifier) return false
  return isEnterKey(event, options.monacoEnterKeyCode)
}

/**
 * クエリ履歴の前後移動（修飾なしの ArrowUp / ArrowDown）かを判定する。
 * IME 変換中や修飾キー併用時は null を返す。
 */
export function getHistoryNavigationDirection(event, options = {}) {
  if (!event) return null
  if (
    isImeComposingEvent(event, {
      isComposing: options.isComposing === true,
    })
  ) {
    return null
  }

  const browserEvent = getBrowserEvent(event)
  const hasAnyModifier = Boolean(
    browserEvent?.metaKey ||
      event.metaKey ||
      browserEvent?.ctrlKey ||
      event.ctrlKey ||
      browserEvent?.altKey ||
      event.altKey ||
      browserEvent?.shiftKey ||
      event.shiftKey
  )
  if (hasAnyModifier) return null

  const key = browserEvent?.key ?? event.key
  if (key === "ArrowUp") return "up"
  if (key === "ArrowDown") return "down"
  return null
}

function normalizeHistoryQuery(value, maxQueryLength) {
  if (typeof value !== "string") return null
  const query = value.trimStart()
  const trimmed = query.trimEnd()
  if (!trimmed || trimmed.length > maxQueryLength) return null
  if (!trimmed.endsWith("0'") || query === trimmed) return trimmed

  // 先頭の空白を戻すと未閉じの引用符が解消する場合だけ、0' の文字として残す。
  // 引用済みの '0' やコメント内の 0' の後ろは通常の末尾空白として扱う。
  const space = query[trimmed.length]
  if (space === "\n" || space === "\r") return trimmed
  const candidate = trimmed + space
  if (isInsideCommentOrQuote(trimmed) && !isInsideCommentOrQuote(candidate)) {
    return candidate.length <= maxQueryLength ? candidate : null
  }
  return trimmed
}

/**
 * 保存済み履歴配列をサニタイズし、連続重複排除と最大件数上限を適用する。
 */
export function sanitizeHistoryEntries(rawEntries, options = {}) {
  if (!Array.isArray(rawEntries)) return []

  const maxEntries =
    typeof options.maxEntries === "number" && options.maxEntries > 0
      ? Math.floor(options.maxEntries)
      : DEFAULT_MAX_HISTORY_ENTRIES
  const maxQueryLength =
    typeof options.maxQueryLength === "number" && options.maxQueryLength > 0
      ? Math.floor(options.maxQueryLength)
      : DEFAULT_MAX_QUERY_LENGTH

  const result = []
  for (const item of rawEntries) {
    const normalized = normalizeHistoryQuery(item, maxQueryLength)
    if (!normalized) continue
    if (result.length > 0 && result[result.length - 1] === normalized) continue
    result.push(normalized)
  }

  if (result.length > maxEntries) {
    return result.slice(result.length - maxEntries)
  }
  return result
}

/**
 * 履歴配列の末尾へクエリを追加する（空白除去・連続重複排除・上限件数切り詰め）。
 */
export function appendQueryHistoryEntry(entries, rawQuery, options = {}) {
  const base = Array.isArray(entries) ? [...entries] : []
  const maxEntries =
    typeof options.maxEntries === "number" && options.maxEntries > 0
      ? Math.floor(options.maxEntries)
      : DEFAULT_MAX_HISTORY_ENTRIES
  const maxQueryLength =
    typeof options.maxQueryLength === "number" && options.maxQueryLength > 0
      ? Math.floor(options.maxQueryLength)
      : DEFAULT_MAX_QUERY_LENGTH

  const normalized = normalizeHistoryQuery(rawQuery, maxQueryLength)
  if (!normalized) return base
  if (base.length > 0 && base[base.length - 1] === normalized) return base

  base.push(normalized)
  if (base.length > maxEntries) {
    return base.slice(base.length - maxEntries)
  }
  return base
}

function resolveDefaultStorage() {
  try {
    return typeof window !== "undefined" ? window.sessionStorage : null
  } catch (_error) {
    return null
  }
}

/**
 * sessionStorage 連携付きのクエリ履歴ストアを作成する。
 */
export function createQueryHistory(options = {}) {
  const storage =
    options.storage !== undefined ? options.storage : resolveDefaultStorage()
  const storageKey = options.storageKey || DEFAULT_QUERY_HISTORY_STORAGE_KEY
  const maxEntries =
    typeof options.maxEntries === "number" && options.maxEntries > 0
      ? Math.floor(options.maxEntries)
      : DEFAULT_MAX_HISTORY_ENTRIES
  const maxQueryLength =
    typeof options.maxQueryLength === "number" && options.maxQueryLength > 0
      ? Math.floor(options.maxQueryLength)
      : DEFAULT_MAX_QUERY_LENGTH

  let entries = loadEntries()
  let cursor = -1
  let draft = ""

  function loadEntries() {
    if (!storage || typeof storage.getItem !== "function") return []
    try {
      const raw = storage.getItem(storageKey)
      if (!raw) return []
      const parsed = JSON.parse(raw)
      return sanitizeHistoryEntries(parsed, { maxEntries, maxQueryLength })
    } catch (_error) {
      return []
    }
  }

  function persistEntries() {
    if (!storage || typeof storage.setItem !== "function") return
    try {
      storage.setItem(storageKey, JSON.stringify(entries))
    } catch (_error) {
      // プライベートブラウジングや容量超過時はインメモリ保持のみで続行する
    }
  }

  return {
    getEntries() {
      return [...entries]
    },
    getCursor() {
      return cursor
    },
    isNavigating() {
      return cursor !== -1
    },
    record(query) {
      const next = appendQueryHistoryEntry(entries, query, {
        maxEntries,
        maxQueryLength,
      })
      const changed =
        next.length !== entries.length ||
        next.some((item, idx) => item !== entries[idx])
      entries = next
      cursor = -1
      draft = ""
      if (changed) {
        persistEntries()
      }
      return [...entries]
    },
    navigateUp(currentValue) {
      if (entries.length === 0) {
        return { changed: false, value: currentValue }
      }
      if (cursor === -1) {
        draft = typeof currentValue === "string" ? currentValue : ""
        cursor = entries.length - 1
        return { changed: true, value: entries[cursor] }
      }
      if (cursor > 0) {
        cursor -= 1
        return { changed: true, value: entries[cursor] }
      }
      return { changed: false, value: entries[0] }
    },
    navigateDown(currentValue) {
      if (cursor === -1) {
        return { changed: false, value: currentValue }
      }
      if (cursor < entries.length - 1) {
        cursor += 1
        return { changed: true, value: entries[cursor] }
      }
      const restored = draft
      cursor = -1
      draft = ""
      return { changed: true, value: restored }
    },
    resetNavigation() {
      cursor = -1
      draft = ""
    },
  }
}

/**
 * クエリ実行ボタンが実行中（disabled / aria-busy="true"）かを判定する。
 */
export function isQuerySubmissionDisabled(
  doc,
  { runButtonId = DEFAULT_RUN_BUTTON_ID } = {}
) {
  if (!doc || typeof doc.getElementById !== "function") return false
  const runButton = doc.getElementById(runButtonId)
  if (!runButton) return false
  return (
    runButton.disabled === true ||
    runButton.getAttribute?.("aria-busy") === "true"
  )
}

/**
 * Monaco Editor の最新コードを隠し入力フィールド（#prolog-code）へ同期する。
 */
export function syncEditorCodeToInput(
  editor,
  doc,
  { codeInputId = DEFAULT_CODE_INPUT_ID } = {}
) {
  if (!editor || typeof editor.getValue !== "function") return false
  if (typeof editor.getModel === "function" && !editor.getModel()) return false
  if (!doc || typeof doc.getElementById !== "function") return false

  const codeInput = doc.getElementById(codeInputId)
  if (!codeInput) return false

  codeInput.value = editor.getValue()
  return true
}

/**
 * 実行中ガードとコード同期を行ったうえで #query-form を送信する。
 */
export function submitQueryForm({
  doc = typeof document !== "undefined" ? document : null,
  editor = null,
  formId = DEFAULT_QUERY_FORM_ID,
  runButtonId = DEFAULT_RUN_BUTTON_ID,
  codeInputId = DEFAULT_CODE_INPUT_ID,
} = {}) {
  if (!doc || typeof doc.getElementById !== "function") return false
  if (isQuerySubmissionDisabled(doc, { runButtonId })) return false

  const form = doc.getElementById(formId)
  if (!form) return false

  syncEditorCodeToInput(editor, doc, { codeInputId })

  if (typeof form.requestSubmit === "function") {
    const runButton = doc.getElementById(runButtonId)
    if (
      runButton &&
      !runButton.disabled &&
      (typeof form.contains !== "function" || form.contains(runButton))
    ) {
      form.requestSubmit(runButton)
    } else {
      form.requestSubmit()
    }
    return true
  }

  if (typeof form.dispatchEvent === "function") {
    const submitEvent =
      typeof Event === "function"
        ? new Event("submit", { bubbles: true, cancelable: true })
        : { type: "submit", bubbles: true, cancelable: true }
    form.dispatchEvent(submitEvent)
    return true
  }

  return false
}

/**
 * 指定された Monaco Editor インスタンスへ Cmd/Ctrl+Enter の即時実行を接続する。
 * 同一インスタンスへの多重登録を防ぎ、再マウント時は古いリスナーを破棄する。
 */
export function attachEditorShortcuts(editor, options = {}) {
  if (!editor || typeof editor.onKeyDown !== "function") return null

  if (activeEditorBinding && activeEditorBinding.editor === editor) {
    return activeEditorBinding
  }

  if (activeEditorBinding) {
    activeEditorBinding.dispose()
    activeEditorBinding = null
  }

  const doc =
    options.doc || (typeof document !== "undefined" ? document : null)
  const formId = options.formId || DEFAULT_QUERY_FORM_ID
  const runButtonId = options.runButtonId || DEFAULT_RUN_BUTTON_ID
  const codeInputId = options.codeInputId || DEFAULT_CODE_INPUT_ID
  const monaco = options.monaco || globalThis.monaco || null
  const imeState = { now: options.now, guardMs: options.guardMs }

  const disposable = editor.onKeyDown((event) => {
    const monacoEnterKeyCode =
      monaco?.KeyCode?.Enter ?? globalThis.monaco?.KeyCode?.Enter
    if (!isRunShortcutKeyEvent(event, { ...imeState, monacoEnterKeyCode })) {
      return
    }

    event.preventDefault?.()
    event.stopPropagation?.()
    if (isRepeatKeyEvent(event)) return
    submitQueryForm({ doc, editor, formId, runButtonId, codeInputId })
  })

  let disposeListener = null
  const binding = {
    editor,
    imeState,
    dispose() {
      disposable?.dispose?.()
      disposeListener?.dispose?.()
      disposeListener = null
      if (activeEditorBinding === binding) {
        activeEditorBinding = null
      }
    },
  }

  if (typeof editor.onDidDispose === "function") {
    disposeListener = editor.onDidDispose(() => {
      binding.dispose()
    })
  }

  activeEditorBinding = binding
  return binding
}

function isTargetPrologEditorEvent(event) {
  const target = event?.target
  const container = target?.closest?.(
    "[data-completions-url], [data-editor-language], #prolog-editor-container"
  )
  return Boolean(
    container ||
      target?.dataset?.completionsUrl ||
      target?.dataset?.editorLanguage ||
      event?.detail?.editor?.path?.endsWith?.(".pl") ||
      event?.detail?.editor?.path?.endsWith?.(".pro")
  )
}

/**
 * ページ全体でショートカット実行・IME 誤送信抑止・クエリ履歴を 1 回だけ初期化する。
 */
export function initEditorShortcuts(options = {}) {
  const win = options.win || (typeof window !== "undefined" ? window : null)
  const doc = options.doc || (typeof document !== "undefined" ? document : null)
  if (!win || !doc) return null

  if (activeController && activeController.win === win && activeController.doc === doc) {
    return activeController
  }

  if (activeController) {
    activeController.dispose()
    activeController = null
  }

  const formId = options.formId || DEFAULT_QUERY_FORM_ID
  const queryInputId = options.queryInputId || DEFAULT_QUERY_INPUT_ID
  const runButtonId = options.runButtonId || DEFAULT_RUN_BUTTON_ID
  const codeInputId = options.codeInputId || DEFAULT_CODE_INPUT_ID
  const now = typeof options.now === "function" ? options.now : Date.now
  const guardMs =
    typeof options.guardMs === "number"
      ? options.guardMs
      : COMPOSITION_END_GUARD_MS

  const history = createQueryHistory({
    storage: options.storage,
    storageKey: options.storageKey,
    maxEntries: options.maxEntries,
    maxQueryLength: options.maxQueryLength,
  })

  const queryIme = { now, guardMs }

  const onEditorMounted = (event) => {
    if (!isTargetPrologEditorEvent(event)) return
    const editor = event?.detail?.editor?.standalone_code_editor
    if (!editor) return

    const monaco =
      options.monaco ||
      event?.detail?.monaco ||
      event?.detail?.editor?.monaco ||
      globalThis.monaco ||
      null

    attachEditorShortcuts(editor, {
      doc,
      monaco,
      now,
      guardMs,
      formId,
      runButtonId,
      codeInputId,
    })
  }

  // 変換状態は入力欄ごとに保持し、Monaco の再生成時には古い状態を引き継がない。
  const imeStateFor = (event) => {
    if (event?.target?.id === queryInputId) return queryIme
    return isTargetPrologEditorEvent(event) ? activeEditorBinding?.imeState : null
  }

  const onCompositionStart = (event) => {
    const state = imeStateFor(event)
    if (state) state.isComposing = true
  }

  const onCompositionEnd = (event) => {
    const state = imeStateFor(event)
    if (!state) return
    state.isComposing = false
    state.lastCompositionEndAt = now()
  }

  const onFocusOut = (event) => {
    const state = imeStateFor(event)
    if (state) state.isComposing = false
  }

  const onDocumentInput = (event) => {
    if (event?.target?.id !== queryInputId) return
    history.resetNavigation()
  }

  const onDocumentKeyDown = (event) => {
    const target = event?.target
    if (!target || target.id !== queryInputId) return

    // IME 変換中または変換確定直後の Enter / Cmd+Enter / Ctrl+Enter による誤送信を抑止する
    if (isEnterKey(event) && isImeComposingEvent(event, queryIme)) {
      event.preventDefault?.()
      return
    }

    if (isRunShortcutKeyEvent(event, queryIme)) {
      event.preventDefault?.()
      if (isRepeatKeyEvent(event)) return
      submitQueryForm({
        doc,
        editor: activeEditorBinding?.editor || null,
        formId,
        runButtonId,
        codeInputId,
      })
      return
    }

    if (isPlainEnterKeyEvent(event)) {
      if (
        isRepeatKeyEvent(event) ||
        isQuerySubmissionDisabled(doc, { runButtonId })
      ) {
        event.preventDefault?.()
      }
      return
    }

    const direction = getHistoryNavigationDirection(event, queryIme)
    if (!direction) return

    const result =
      direction === "up"
        ? history.navigateUp(target.value)
        : history.navigateDown(target.value)

    if (result.changed) {
      event.preventDefault?.()
      target.value = result.value
      if (typeof target.setSelectionRange === "function") {
        target.setSelectionRange(result.value.length, result.value.length)
      }
    } else if (direction === "up" && history.isNavigating()) {
      event.preventDefault?.()
    }
  }

  const onDocumentSubmit = (event) => {
    const isDebugStart = event?.target?.id === "debug-start-form"
    if (!isDebugStart && event?.target?.id !== formId) return

    // 実行中または IME 変換中のフォーム送信を二重防御で抑止する
    // 変換確定直後の時間ガードは keydown の Enter 誤送信のみに限定し、
    // 変換確定（blur）直後の実行ボタンクリックによる submit は妨げない
    // LiveView の window bubble リスナーへ到達しないよう伝播も止める
    if (
      isQuerySubmissionDisabled(doc, { runButtonId: isDebugStart ? "start-debug-button" : runButtonId }) ||
      isImeComposingEvent(event, { isComposing: queryIme.isComposing === true })
    ) {
      event.preventDefault?.()
      event.stopPropagation?.()
      event.stopImmediatePropagation?.()
      return
    }

    const queryInput = doc.getElementById(queryInputId)
    if (queryInput && typeof queryInput.value === "string") {
      history.record(queryInput.value)
    }
  }

  win.addEventListener("lme:editor_mounted", onEditorMounted)
  doc.addEventListener("compositionstart", onCompositionStart, true)
  doc.addEventListener("compositionend", onCompositionEnd, true)
  doc.addEventListener("focusout", onFocusOut, true)
  doc.addEventListener("input", onDocumentInput, true)
  doc.addEventListener("keydown", onDocumentKeyDown, true)
  doc.addEventListener("submit", onDocumentSubmit, true)

  const controller = {
    win,
    doc,
    history,
    dispose() {
      win.removeEventListener("lme:editor_mounted", onEditorMounted)
      doc.removeEventListener("compositionstart", onCompositionStart, true)
      doc.removeEventListener("compositionend", onCompositionEnd, true)
      doc.removeEventListener("focusout", onFocusOut, true)
      doc.removeEventListener("input", onDocumentInput, true)
      doc.removeEventListener("keydown", onDocumentKeyDown, true)
      doc.removeEventListener("submit", onDocumentSubmit, true)
      if (activeEditorBinding) {
        activeEditorBinding.dispose()
      }
      if (activeController === controller) {
        activeController = null
      }
    },
  }

  activeController = controller
  return controller
}

/**
 * 登録済みのリスナーと状態をすべてリセットする（主に単体テスト用）。
 */
export function resetEditorShortcutsState() {
  if (activeController) {
    activeController.dispose()
    activeController = null
  }
  if (activeEditorBinding) {
    activeEditorBinding.dispose()
    activeEditorBinding = null
  }
}
