import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import test from "node:test"
import {
  attachPrologLanguageFeatures,
  resetLanguageFeaturesState,
} from "../../assets/js/prolog_language_features.js"

// mix compile 前でも、ビルドキャッシュに依存せず実際の Colocated Hook をテストする。
const source = await readFile(
  new URL("../../lib/mosa_ide_web/live/editor_live.ex", import.meta.url),
  "utf8"
)
const [, script] = source.match(/<script[^>]*name="\.PrologEditorPersistence"[^>]*>([\s\S]*?)<\/script>/)
const { default: persistence } = await import("data:text/javascript," + encodeURIComponent(script))

function createEditor() {
  let code = "initial."
  let changed
  return {
    getValue: () => code,
    setValue(value) {
      code = value
      changed?.()
    },
    onDidChangeModelContent(fn) {
      changed = fn
      return { dispose() { changed = null } }
    },
  }
}

function mountEditor(t) {
  const saved = new Map()
  const input = { value: "" }
  const query = Object.assign(new EventTarget(), { value: "original." })
  const debug = { value: query.value }
  const fields = { "prolog-code": input, "prolog-query": query, "debug-expression": debug }
  const events = []
  const handlers = {}
  const storageKey = "test:main.pl"
  globalThis.window = Object.assign(new EventTarget(), {
    clearTimeout,
    setTimeout,
    sessionStorage: {
      getItem: (key) => saved.get(key) ?? null,
      setItem: (key, value) => saved.set(key, value),
    },
  })
  globalThis.document = Object.assign(new EventTarget(), {
    getElementById: (id) => fields[id] ?? null,
  })
  const hook = {
    ...persistence,
    el: Object.assign(new EventTarget(), { dataset: { storageKey } }),
    handleEvent: (name, fn) => { handlers[name] = fn },
    pushEvent: (name) => events.push(name),
  }
  const editor = createEditor()
  hook.mounted()
  hook.onEditorMounted({ detail: { editor: { standalone_code_editor: editor } } })
  t.after(() => {
    if (hook.editor) hook.destroyed()
    delete globalThis.document
    delete globalThis.window
  })
  const requestPreset = () => {
    const load_seq = { value: "" }
    hook.onDocumentSubmit({ target: { id: "preset-form", elements: { load_seq } } })
    return (code) => handlers["prolog:load_preset"]({ load_seq: load_seq.value, code, query: "sample." })
  }
  return { hook, editor, input, query, debug, events, requestPreset, stored: () => saved.get(storageKey) }
}

function startRead(hook, name) {
  let finish
  const buffer = new Promise(resolve => { finish = resolve })
  const pending = hook.handleFileSelected({ name, size: 10, arrayBuffer: () => buffer })
  return async (code) => {
    finish(new TextEncoder().encode(code).buffer)
    await pending
  }
}

test("先に選択したファイルが遅れて届いても新しいコードと保存値を維持する", async (t) => {
  const { hook, editor, input, events, stored } = mountEditor(t)
  const first = startRead(hook, "old.pl")
  const second = startRead(hook, "new.pl")
  await second("new.")
  await first("old.")
  assert.equal(editor.getValue(), "new.")
  assert.equal(input.value, "new.")
  assert.equal(stored(), "new.")
  assert.deepEqual(events, ["clear_editor_diagnostics"])
})

test("読込中の手入力・プリセット切替・画面破棄で古い読込を無効にする", async (t) => {
  const { hook, editor, requestPreset, stored } = mountEditor(t)
  const edited = startRead(hook, "old.pl")
  editor.setValue("edited.")
  await edited("old.")
  assert.equal(editor.getValue(), "edited.")

  const replaced = startRead(hook, "old.pl")
  requestPreset()("preset.")
  await replaced("old.")
  assert.equal(editor.getValue(), "preset.")
  assert.equal(stored(), "preset.")

  const unmounted = startRead(hook, "old.pl")
  hook.destroyed()
  await unmounted("old.")
  assert.equal(stored(), "preset.")
})

test("遅れたサンプル応答で手入力・読込済みファイル・クエリを上書きしない", async (t) => {
  const { hook, editor, input, query, debug, requestPreset, stored } = mountEditor(t)
  const beforeEdit = requestPreset()
  editor.setValue("edited.")
  beforeEdit("old.")
  hook.onDocumentSubmit({ target: { id: "query-form" } })
  assert.equal(editor.getValue(), "edited.")
  assert.equal(input.value, "edited.")
  assert.equal(stored(), "edited.")

  const beforeFile = requestPreset()
  await startRead(hook, "new.pl")("new.")
  beforeFile("old.")
  assert.equal(editor.getValue(), "new.")
  assert.equal(input.value, "new.")
  assert.equal(stored(), "new.")
  assert.equal(query.value, "original.")
  assert.equal(debug.value, "original.")
})

test("連続したサンプル読込は最新の応答だけをコード・クエリ・退避先へ反映する", (t) => {
  const { editor, input, query, debug, requestPreset, stored } = mountEditor(t)
  const first = requestPreset()
  const second = requestPreset()
  first("old.")
  assert.equal(editor.getValue(), "initial.")
  second("new.")
  assert.equal(editor.getValue(), "new.")
  assert.equal(input.value, "new.")
  assert.equal(stored(), "new.")
  assert.equal(query.value, "sample.")
  assert.equal(debug.value, "sample.")
})

test("サンプルの応答待ちに書き換えたクエリを実行とデバッグで維持する", (t) => {
  const { editor, query, debug, requestPreset } = mountEditor(t)
  const reply = requestPreset()
  query.value = "edited(X)."
  reply("new.")
  assert.equal(editor.getValue(), "new.")
  assert.equal(query.value, "edited(X).")
  assert.equal(debug.value, "edited(X).")
})

test("サンプルの応答待ちに旧本文を実行した場合だけ反映時にも診断を無効化する", (t) => {
  const { hook, editor, events, requestPreset } = mountEditor(t)
  requestPreset()("first.")
  assert.deepEqual(events, [])
  const reply = requestPreset()
  hook.onDocumentSubmit({ target: { id: "query-form" } })
  reply("new.")
  assert.equal(editor.getValue(), "new.")
  assert.deepEqual(events, ["clear_editor_diagnostics"])
})

test("診断クリアの送信失敗時は最新の要求だけ待機を解除する", async (t) => {
  const { hook } = mountEditor(t)
  const applied = []
  const monaco = { editor: { setModelMarkers: (_model, _owner, markers) => applied.push(markers) } }
  const model = { getLineCount: () => 1, getLineContent: () => "a." }
  attachPrologLanguageFeatures({ monaco, editor: { getModel: () => model } })
  t.after(resetLanguageFeaturesState)
  const send = (message) => {
    const detail = { markers: [{ severity: "error", line: 1, column: 1, message }] }
    window.dispatchEvent(new CustomEvent("phx:prolog:diagnostics", { detail }))
  }

  const failures = []
  hook.pushEvent = () => new Promise((_resolve, reject) => failures.push(reject))
  const first = hook.requestDiagnosticsClear()
  const latest = hook.requestDiagnosticsClear()
  failures[0](new Error("offline"))
  await first
  send("stale")
  assert.equal(applied.length, 0)
  failures[1](new Error("offline"))
  await latest
  send("new")
  assert.equal(applied.at(-1)?.[0]?.message, "new")
})

test("保存待ちに旧モデルが破棄されても、再マウント時に最新の編集と空文字を復元する", (t) => {
  const { hook, input, stored } = mountEditor(t)
  hook.saveNow()
  for (const text of ["edited.", ""]) {
    const old = hook.editor
    old.setValue(text)
    old.getValue = () => ""
    const next = createEditor()
    hook.onEditorMounted({ detail: { editor: { standalone_code_editor: next } } })
    assert.equal(next.getValue(), text)
    assert.equal(input.value, text)
    assert.equal(stored(), text)
  }
})

test("診断バーがなくても実行後の最初の編集で一度だけ診断を無効化する", (t) => {
  const { hook, editor, events } = mountEditor(t)
  editor.setValue("before.")
  assert.deepEqual(events, [])
  for (const id of ["query-form", "test-runner-form", "debug-start-form", "build-form"]) {
    hook.onDocumentSubmit({ target: { id } })
    editor.setValue("editing.")
    editor.setValue("edited.")
    assert.deepEqual(events.splice(0), ["clear_editor_diagnostics"])
  }
})
