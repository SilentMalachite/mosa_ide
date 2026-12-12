import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import test from "node:test"

// mix compile 前でも、ビルドキャッシュに依存せず実際の Colocated Hook をテストする。
const source = await readFile(
  new URL("../../lib/mosa_ide_web/live/editor_live.ex", import.meta.url),
  "utf8"
)
const [, script] = source.match(/<script[^>]*name="\.PrologEditorPersistence"[^>]*>([\s\S]*?)<\/script>/)
const { default: persistence } = await import("data:text/javascript," + encodeURIComponent(script))

function mountEditor(t) {
  const saved = new Map()
  const input = { value: "" }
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
    getElementById: (id) => id === "prolog-code" ? input : null,
  })
  const hook = {
    ...persistence,
    el: Object.assign(new EventTarget(), { dataset: { storageKey } }),
    handleEvent: (name, fn) => { handlers[name] = fn },
    pushEvent: (name) => events.push(name),
  }
  let code = "initial."
  let changed
  const editor = {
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
  hook.mounted()
  hook.onEditorMounted({ detail: { editor: { standalone_code_editor: editor } } })
  t.after(() => {
    if (hook.editor) hook.destroyed()
    delete globalThis.document
    delete globalThis.window
  })
  return { hook, editor, input, events, handlers, stored: () => saved.get(storageKey) }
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
  const { hook, editor, handlers, stored } = mountEditor(t)
  const edited = startRead(hook, "old.pl")
  editor.setValue("edited.")
  await edited("old.")
  assert.equal(editor.getValue(), "edited.")

  const replaced = startRead(hook, "old.pl")
  handlers["prolog:load_preset"]({ code: "preset." })
  await replaced("old.")
  assert.equal(editor.getValue(), "preset.")
  assert.equal(stored(), "preset.")

  const unmounted = startRead(hook, "old.pl")
  hook.destroyed()
  await unmounted("old.")
  assert.equal(stored(), "preset.")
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
