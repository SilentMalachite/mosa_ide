import test from "node:test"
import assert from "node:assert/strict"

import {
  DEFAULT_LANGUAGE_ID,
  FETCH_FAILURE_COOLDOWN_MS,
  MAX_BUFFER_SCAN_CHARS,
  PROLOG_RADIX_INTEGER_PATTERN,
  PROLOG_VARIABLE_PATTERN,
  PROLOG_WORD_PATTERN,
  alignTruncatedTextBeforeCursor,
  attachPrologCompletion,
  buildCompletionItems,
  detectCompletionContext,
  extractImportedModules,
  extractPrefixBeforeCursor,
  extractUserDefinedPredicates,
  fetchCompletionCatalog,
  initPrologCompletion,
  isInsideCommentOrQuote,
  isPrologIdentCodePoint,
  registerPrologLanguage,
  resetCompletionState,
} from "../../assets/js/prolog_completion.js"

const SAMPLE_CATALOG = [
  {
    name: "true",
    arity: 0,
    indicator: "true/0",
    kind: "control",
    module: null,
    signature: "true",
    snippet: "true",
    detail: "制御構文",
    documentation: "常に成功します。",
  },
  {
    name: "\\+",
    arity: 1,
    indicator: "\\+/1",
    kind: "control",
    module: null,
    signature: "\\+(Goal)",
    snippet: "\\\\+(${1:Goal})",
    detail: "失敗による否定",
    documentation: "Goal が証明できない場合に成功します。",
  },
  {
    name: "dynamic",
    arity: 1,
    indicator: "dynamic/1",
    kind: "directive",
    module: null,
    signature: "dynamic(Name/Arity)",
    snippet: "dynamic(${1:pred}/${2:1})",
    detail: "動的述語宣言ディレクティブ",
    documentation: "動的述語を宣言します。",
  },
  {
    name: "atom",
    arity: 1,
    indicator: "atom/1",
    kind: "builtin",
    module: null,
    signature: "atom(Term)",
    snippet: "atom(${1:Term})",
    detail: "組み込み述語",
    documentation: "アトム判定です。",
  },
  {
    name: "lists",
    arity: null,
    indicator: "library(lists)",
    kind: "library",
    module: "lists",
    signature: "library(lists)",
    snippet: "lists",
    detail: "標準ライブラリ",
    documentation: "リスト操作ライブラリです。",
  },
  {
    name: "member",
    arity: 2,
    indicator: "member/2",
    kind: "stdlib",
    module: "lists",
    signature: "member(Elem, List)",
    snippet: "member(${1:Elem}, ${2:List})",
    detail: "標準ライブラリ (lists)",
    documentation: "要素判定です。",
  },
  {
    name: "ord_union",
    arity: 3,
    indicator: "ord_union/3",
    kind: "stdlib",
    module: "ordsets",
    signature: "ord_union(Set1, Set2, Union)",
    snippet: "ord_union(${1:Set1}, ${2:Set2}, ${3:Union})",
    detail: "標準ライブラリ (ordsets)",
    documentation: "和集合を計算します。",
  },
  {
    name: "\\+",
    arity: 1,
    indicator: "\\+/1",
    kind: "stdlib",
    module: "mod",
    signature: "\\+(Goal)",
    snippet: "\\\\+(${1:Goal})",
    detail: "標準ライブラリ (mod)",
    documentation: "修飾付き否定述語です。",
  },
  {
    name: "=",
    arity: 3,
    indicator: "=/3",
    kind: "stdlib",
    module: "mod",
    signature: "=(X, Y, Truth)",
    snippet: "=(${1:X}, ${2:Y}, ${3:Truth})",
    detail: "標準ライブラリ (mod)",
    documentation: "修飾付き等価述語です。",
  },
  {
    name: "backtick_op",
    arity: 1,
    indicator: "backtick_op/1",
    kind: "builtin",
    module: null,
    signature: "`op`(Arg1)",
    snippet: "`op`(${1:Arg1})",
    detail: "組み込み述語",
    documentation: "バッククォートを含むシグネチャの検証用です。",
  },
]

function createMockMonaco() {
  const registeredLanguages = []
  let languageConfig = null
  let monarchProvider = null
  let completionProvider = null
  let providerRegisterCount = 0

  const monaco = {
    languages: {
      CompletionItemKind: {
        Method: 0,
        Function: 1,
        Module: 8,
        Operator: 11,
        Keyword: 17,
      },
      CompletionItemInsertTextRule: {
        InsertAsSnippet: 4,
      },
      getLanguages() {
        return registeredLanguages
      },
      register(lang) {
        registeredLanguages.push(lang)
      },
      setLanguageConfiguration(_id, config) {
        languageConfig = config
      },
      setMonarchTokensProvider(_id, provider) {
        monarchProvider = provider
      },
      registerCompletionItemProvider(_id, provider) {
        providerRegisterCount += 1
        completionProvider = provider
        return { dispose() {} }
      },
    },
    editor: {
      setModelLanguage(model, langId) {
        model._languageId = langId
      },
    },
  }

  return {
    monaco,
    getState: () => ({
      registeredLanguages,
      languageConfig,
      monarchProvider,
      completionProvider,
      providerRegisterCount,
    }),
  }
}

function createMockModel(initialText, languageId = "plaintext") {
  let text = initialText
  let versionId = 1
  let getValueCalls = 0
  let getValueInRangeArgs = []

  const getLines = () => text.split("\n")

  const model = {
    _languageId: languageId,
    getLanguageId() {
      return model._languageId
    },
    getVersionId() {
      return versionId
    },
    getValue() {
      getValueCalls += 1
      return text
    },
    setValue(nextText) {
      text = nextText
      versionId += 1
    },
    getLineContent(lineNumber) {
      return getLines()[lineNumber - 1] ?? ""
    },
    getOffsetAt(position) {
      const lines = getLines()
      let offset = 0
      for (let i = 0; i < position.lineNumber - 1; i += 1) {
        offset += lines[i].length + 1
      }
      return offset + (position.column - 1)
    },
    getPositionAt(offset) {
      const clamped = Math.max(0, Math.min(offset, text.length))
      const before = text.slice(0, clamped)
      const lines = before.split("\n")
      return {
        lineNumber: lines.length,
        column: lines[lines.length - 1].length + 1,
      }
    },
    getValueInRange(range) {
      getValueInRangeArgs.push(range)
      const start = model.getOffsetAt({
        lineNumber: range.startLineNumber,
        column: range.startColumn,
      })
      const end = model.getOffsetAt({
        lineNumber: range.endLineNumber,
        column: range.endColumn,
      })
      return text.slice(start, end)
    },
    getStats() {
      return { getValueCalls, getValueInRangeArgs }
    },
  }

  return model
}

test.beforeEach(() => {
  resetCompletionState()
})

test("変数入力時はすべての文脈で補完を抑止し、triggerCharacters に '_' を含めない", () => {
  assert.deepEqual(detectCompletionContext("foo(_", "foo(_"), {
    type: "suppressed",
    prefix: "_",
  })
  assert.deepEqual(detectCompletionContext("foo(_太郎", "foo(_太郎"), {
    type: "suppressed",
    prefix: "_太郎",
  })
  assert.deepEqual(detectCompletionContext("foo(Atom", "foo(Atom"), {
    type: "suppressed",
    prefix: "Atom",
  })
  assert.deepEqual(detectCompletionContext("use_module(library(List", "use_module(library(List"), {
    type: "suppressed",
    prefix: "List",
  })
  assert.deepEqual(detectCompletionContext("lists:Member", "lists:Member"), {
    type: "suppressed",
    prefix: "Member",
  })
  assert.deepEqual(detectCompletionContext(":- Dynamic", ":- Dynamic"), {
    type: "suppressed",
    prefix: "Dynamic",
  })

  // 小文字アトムや日本語述語は抑止されない
  assert.deepEqual(detectCompletionContext("foo(atom", "foo(atom"), {
    type: "general",
    prefix: "atom",
  })
  assert.deepEqual(detectCompletionContext("foo(ひらがな", "foo(ひらがな"), {
    type: "general",
    prefix: "ひらがな",
  })

  // triggerCharacters の確認
  const { monaco, getState } = createMockMonaco()
  const model = createMockModel("foo(_")
  attachPrologCompletion({
    monaco,
    editor: { getModel: () => model },
    fetchImpl: async () => ({ ok: true, json: async () => ({ items: SAMPLE_CATALOG }) }),
  })
  assert.deepEqual(getState().completionProvider.triggerCharacters, [":", "("])
})

test("I-1: シングルクォート内の '/*' や '\"'、偽 use_module に影響されずインポート抽出できる", () => {
  const src = [
    "msg1 :- write('/*'), write('\"').",
    "msg2 :- write('use_module(library(ordsets))').",
    "msg3 :- write('unterminated",
    ":- use_module(library(lists)).",
    ":- use_module(library('japanese')).",
    ":- reexport(library('pairs'), [pairs_keys/2]).",
    "% :- use_module(library(commented_out)).",
    "/* :- use_module(library(block_commented)). */",
    'str :- X = "use_module(library(in_double_quote))".',
    "マイuse_module(library(not_a_directive)).",
  ].join("\n")

  const imported = extractImportedModules(src)
  assert.deepEqual(
    [...imported].sort(),
    ["japanese", "lists", "pairs"]
  )
})

test("I-2: =.. 演算子の末尾ピリオドや全角空白後続ピリオドを正しく扱い、節本体ゴールを誤登録しない", () => {
  const src = [
    "convert(Term, List) :-",
    "    Term =.. List,",
    "    body_goal(List).",
    "univ_fact :- a =.. b.",
    "fullwidth_end(X) :- helper(X).\u3000next_pred(Y) :- ok(Y).",
    "日本語述語(入力, 出力) :- 内部処理(入力, 出力).",
  ].join("\n")

  const items = extractUserDefinedPredicates(src)
  const indicators = items.map((item) => item.indicator)

  assert.deepEqual(indicators, [
    "convert/2",
    "univ_fact/0",
    "fullwidth_end/1",
    "next_pred/1",
    "日本語述語/2",
  ])
  assert.ok(!indicators.includes("body_goal/1"))
  assert.ok(!indicators.includes("helper/1"))
  assert.ok(!indicators.includes("内部処理/2"))
})

test("I-3: モジュール修飾付きの記号述語（mod:\\+, mod:=, mod:=..）と :- の境界を正しく判定する", () => {
  assert.equal(extractPrefixBeforeCursor("mod:\\+"), "\\+")
  assert.equal(extractPrefixBeforeCursor("mod:="), "=")
  assert.equal(extractPrefixBeforeCursor("mod:=.."), "=..")
  assert.equal(extractPrefixBeforeCursor("日本語:\\+"), "\\+")
  assert.equal(extractPrefixBeforeCursor(":-"), "")
  assert.equal(extractPrefixBeforeCursor("foo:-"), "")
  assert.equal(extractPrefixBeforeCursor("mod::+"), "")
  assert.equal(extractPrefixBeforeCursor("Var:\\+"), "")

  assert.deepEqual(detectCompletionContext("mod:\\+", "mod:\\+"), {
    type: "module_qualified",
    moduleName: "mod",
    prefix: "\\+",
  })
  assert.deepEqual(detectCompletionContext("mod:=", "mod:="), {
    type: "module_qualified",
    moduleName: "mod",
    prefix: "=",
  })
  assert.deepEqual(detectCompletionContext(":-", ":-"), {
    type: "directive",
    prefix: "",
  })
  assert.deepEqual(detectCompletionContext("foo:-", "foo:-"), {
    type: "general",
    prefix: "",
  })
})

test("I-6: WeakMap によるモデル版数キャッシュ・文脈別遅延解析・未キャッシュ時の非同期取得と自動回復", async () => {
  const { monaco, getState } = createMockMonaco()
  const model = createMockModel(
    [
      ":- use_module(library(lists)).",
      "my_pred(X) :- mem",
    ].join("\n")
  )

  let fetchCalls = 0
  let shouldFail = true
  let currentTime = 10_000

  const flakyFetch = async () => {
    fetchCalls += 1
    if (shouldFail) {
      return { ok: false, status: 503, json: async () => ({}) }
    }
    return {
      ok: true,
      status: 200,
      json: async () => ({ version: "1", source: "hybrid", items: SAMPLE_CATALOG }),
    }
  }

  const state = attachPrologCompletion({
    monaco,
    editor: { getModel: () => model },
    completionsUrl: "/editor/completions?test=i6",
    fetchImpl: flakyFetch,
    now: () => currentTime,
  })
  await state.ready
  assert.equal(fetchCalls, 1)

  const provider = getState().completionProvider

  // 失敗直後のクールダウン期間内は再送を抑止する（ユーザー定義述語は返る）
  shouldFail = false
  currentTime += FETCH_FAILURE_COOLDOWN_MS - 1
  const duringCooldown = await provider.provideCompletionItems(model, {
    lineNumber: 2,
    column: 18,
  })
  assert.equal(fetchCalls, 1)
  assert.ok(!duringCooldown.suggestions.some((s) => s.label === "member/2"))
  assert.ok(duringCooldown.suggestions.some((s) => s.label === "my_pred/1"))

  // クールダウン経過後、再マウントなしで provideCompletionItems から自動再取得される
  currentTime += 1
  const first = await provider.provideCompletionItems(model, {
    lineNumber: 2,
    column: 18,
  })
  assert.equal(fetchCalls, 2)
  assert.ok(first.suggestions.some((s) => s.label === "member/2"))
  assert.ok(first.suggestions.some((s) => s.label === "my_pred/1"))

  // インポート済み lists の member/2 が未インポート ordsets の ord_union/3 より上位
  const memberItem = first.suggestions.find((s) => s.label === "member/2")
  const ordUnionItem = first.suggestions.find((s) => s.label === "ord_union/3")
  assert.ok(memberItem.sortText < ordUnionItem.sortText)

  // 同一 versionId での再呼び出しはキャッシュヒットし、model.getValue() を再実行しない
  const callsAfterFirst = model.getStats().getValueCalls
  const second = await provider.provideCompletionItems(model, {
    lineNumber: 2,
    column: 18,
  })
  assert.equal(fetchCalls, 2)
  assert.equal(model.getStats().getValueCalls, callsAfterFirst)
  assert.equal(second.suggestions.length, first.suggestions.length)

  // library 文脈ではバッファ全体解析（model.getValue）を行わない
  model.setValue(":- use_module(library(li")
  const callsBeforeLib = model.getStats().getValueCalls
  const libRes = await provider.provideCompletionItems(model, {
    lineNumber: 1,
    column: 25,
  })
  assert.equal(model.getStats().getValueCalls, callsBeforeLib)
  assert.deepEqual(
    libRes.suggestions.map((s) => s.label),
    ["lists"]
  )

  // mod:\+ の置換範囲と候補を検証
  model.setValue("test :- mod:\\+")
  const modOpRes = await provider.provideCompletionItems(model, {
    lineNumber: 1,
    column: 15,
  })
  const negSuggestion = modOpRes.suggestions.find((s) => s.label === "\\+/1")
  assert.ok(negSuggestion)
  assert.deepEqual(negSuggestion.range, {
    startLineNumber: 1,
    startColumn: 13,
    endLineNumber: 1,
    endColumn: 15,
  })
})

test("I-6: 超巨大バッファでも textBeforeCursor の読み取り範囲が MAX_BUFFER_SCAN_CHARS に制限される", async () => {
  const { monaco, getState } = createMockMonaco()
  const padding = "a.\n".repeat(Math.ceil((MAX_BUFFER_SCAN_CHARS + 5000) / 3))
  const fullText = `${padding}goal(x`
  const model = createMockModel(fullText)

  const state = attachPrologCompletion({
    monaco,
    editor: { getModel: () => model },
    completionsUrl: "/editor/completions?test=bounded",
    fetchImpl: async () => ({
      ok: true,
      json: async () => ({ version: "1", source: "static", items: SAMPLE_CATALOG }),
    }),
  })
  await state.ready

  const endPos = model.getPositionAt(fullText.length)
  const provider = getState().completionProvider
  const res = await provider.provideCompletionItems(model, endPos)
  assert.ok(res.suggestions.length > 0)

  const rangeArg = model.getStats().getValueInRangeArgs.at(-1)
  assert.ok(rangeArg.startLineNumber > 1)
})

test("M-2: 日本語識別子境界・Monarch 日本語変数トークン・Markdown バッククォート安全化", () => {
  // 日本語識別子境界（マイlibrary( を誤認しない）
  assert.deepEqual(detectCompletionContext("マイlibrary(", "マイlibrary("), {
    type: "general",
    prefix: "",
  })
  assert.deepEqual(detectCompletionContext("my_library(", "my_library("), {
    type: "general",
    prefix: "",
  })
  assert.deepEqual(
    detectCompletionContext(":- use_module(library(ja", ":- use_module(library(ja"),
    { type: "library", prefix: "ja" }
  )

  // Monarch トークナイザが _結果 や X太郎 を 1 つの変数トークンとして認識する
  const { monaco, getState } = createMockMonaco()
  assert.equal(registerPrologLanguage(monaco, DEFAULT_LANGUAGE_ID), true)
  const rootRules = getState().monarchProvider.tokenizer.root
  const varRule = rootRules.find(([, token]) => token === "variable")
  assert.ok(varRule)
  assert.equal(varRule[0], PROLOG_VARIABLE_PATTERN)
  assert.equal("_結果".match(PROLOG_VARIABLE_PATTERN)?.[0], "_結果")
  assert.equal("X太郎".match(PROLOG_VARIABLE_PATTERN)?.[0], "X太郎")
  assert.equal("_結果、次".match(PROLOG_VARIABLE_PATTERN)?.[0], "_結果")
  assert.equal("ひらがな_カタカナ".match(PROLOG_WORD_PATTERN)?.[0], "ひらがな_カタカナ")

  // documentation.value のコードスパンでバッククォートを含むシグネチャが壊れない
  const suggestions = buildCompletionItems({
    catalogItems: SAMPLE_CATALOG,
    context: { type: "general", prefix: "backtick" },
    range: { startLineNumber: 1, startColumn: 1, endLineNumber: 1, endColumn: 9 },
    monaco,
  })
  const bt = suggestions.find((s) => s.label === "backtick_op/1")
  assert.ok(bt)
  assert.ok(bt.documentation.value.startsWith("**`` `op`(Arg1) ``**\n\n"))

  // 通常シグネチャは単一バッククォートで整形される
  const atomItem = suggestions.find((s) => s.label === "atom/1")
  assert.ok(atomItem.documentation.value.startsWith("**`atom(Term)`**\n\n"))
})

test("コメント・クォート判定と文字コードリテラルの境界および fetchCompletionCatalog の重複排除", async () => {
  assert.equal(isInsideCommentOrQuote("% line comment"), true)
  assert.equal(isInsideCommentOrQuote("/* block comment"), true)
  assert.equal(isInsideCommentOrQuote("/* closed */ foo"), false)
  assert.equal(isInsideCommentOrQuote("write('hello"), true)
  assert.equal(isInsideCommentOrQuote("write('hello')"), false)
  assert.equal(isInsideCommentOrQuote("X = 0'a, foo"), false)
  assert.equal(isInsideCommentOrQuote("X = 0''', foo"), false)
  assert.equal(isPrologIdentCodePoint("あ".codePointAt(0)), true)
  assert.equal(isPrologIdentCodePoint("、".codePointAt(0)), false)
  assert.equal(isPrologIdentCodePoint("　".codePointAt(0)), false)

  let calls = 0
  const slowFetch = async () => {
    calls += 1
    await new Promise((r) => setTimeout(r, 15))
    return { ok: true, json: async () => ({ items: SAMPLE_CATALOG }) }
  }

  const [a, b] = await Promise.all([
    fetchCompletionCatalog("/editor/completions?dedup", slowFetch),
    fetchCompletionCatalog("/editor/completions?dedup", slowFetch),
  ])
  assert.equal(calls, 1)
  assert.equal(a.length, SAMPLE_CATALOG.length)
  assert.equal(b.length, SAMPLE_CATALOG.length)
})

test("I-2: 切り詰めスライスの先頭がコメント・クォート途中でも誤判定せず、同期不能時は補完を抑止する", async () => {
  // 1. 先頭行がクォート途中かつ偽の `/*` を含んでも先頭行スキップで通常コードと正しく判定する
  const alignedQuote = alignTruncatedTextBeforeCursor(
    "unclosed /* not comment'), foo.\na.\ngoal(x"
  )
  assert.equal(alignedQuote, "\ngoal(x")
  assert.equal(isInsideCommentOrQuote(alignedQuote), false)

  // 2. 継続行（`\<LF>`）の途中から切り出された場合も継続行ごとスキップする
  const alignedContinuation = alignTruncatedTextBeforeCursor(
    "continued line \\\nstill quote /* fake').\na.\ngoal(x"
  )
  assert.equal(alignedContinuation, "\ngoal(x")
  assert.equal(isInsideCommentOrQuote(alignedContinuation), false)

  // 3. 先頭がブロックコメント途中で未閉じクォートを含む行で `*/` により閉じる場合、直後から同期する
  const alignedBlockWithQuote = alignTruncatedTextBeforeCursor(
    "comment line 1\ndon't */\ngoal(x"
  )
  assert.equal(alignedBlockWithQuote, "\ngoal(x")
  assert.equal(isInsideCommentOrQuote(alignedBlockWithQuote), false)

  // 4. `*/` で閉じた直後に別のブロックコメントが始まってカーソルがその中にある場合は抑止される
  const alignedReopenedBlock = alignTruncatedTextBeforeCursor(
    "comment line 1\ndon't */ /* next comment\ngoal(x"
  )
  assert.equal(isInsideCommentOrQuote(alignedReopenedBlock), true)

  // 5. 通常コード内の `'*/'` 文字列では誤再同期しない
  const alignedQuotedStarSlash = alignTruncatedTextBeforeCursor(
    "first_line.\nwrite('*/').\ngoal(x"
  )
  assert.equal(alignedQuotedStarSlash, "\ngoal(x")
  assert.equal(isInsideCommentOrQuote(alignedQuotedStarSlash), false)

  // 6. 同期点（文区切り・`*/`）が一切ない巨大コメント／巨大1行では null を返す
  assert.equal(
    alignTruncatedTextBeforeCursor("comment line 1\ncomment line 2\ngoal(x"),
    null
  )
  assert.equal(alignTruncatedTextBeforeCursor("a".repeat(1000)), null)

  // 7. 結合検証: 200,000 文字超の未閉じブロックコメント内では補完候補が空になる
  const { monaco, getState } = createMockMonaco()
  const hugeComment =
    "/*\n" +
    "still inside block comment without period\n".repeat(
      Math.ceil((MAX_BUFFER_SCAN_CHARS + 5000) / 42)
    ) +
    "goal(x"
  const commentModel = createMockModel(hugeComment)

  const state = attachPrologCompletion({
    monaco,
    editor: { getModel: () => commentModel },
    completionsUrl: "/editor/completions?test=i2",
    fetchImpl: async () => ({
      ok: true,
      json: async () => ({ version: "1", source: "static", items: SAMPLE_CATALOG }),
    }),
  })
  await state.ready

  const provider = getState().completionProvider
  const commentRes = await provider.provideCompletionItems(
    commentModel,
    commentModel.getPositionAt(hugeComment.length)
  )
  assert.deepEqual(commentRes.suggestions, [])

  // 8. 結合検証: 200,000 文字超のブロックコメントが閉じた後の通常コードでは補完が出る
  const closedHugeComment =
    "/*\n" +
    "comment line without period\n".repeat(
      Math.ceil((MAX_BUFFER_SCAN_CHARS + 5000) / 28)
    ) +
    "don't */\ngoal(x"
  const closedModel = createMockModel(closedHugeComment)
  const closedRes = await provider.provideCompletionItems(
    closedModel,
    closedModel.getPositionAt(closedHugeComment.length)
  )
  assert.ok(closedRes.suggestions.length > 0)
})

test("I-3: 辞書取得の連続失敗時にクールダウン中は再通信せず、経過後に再試行して回復する", async () => {
  let currentTime = 50_000
  let calls = 0
  let mode = "network_error"

  const simulatedFetch = async () => {
    calls += 1
    if (mode === "network_error") {
      throw new Error("ECONNREFUSED")
    }
    if (mode === "invalid_payload") {
      return { ok: true, status: 200, json: async () => ({ unexpected: true }) }
    }
    return {
      ok: true,
      status: 200,
      json: async () => ({ version: "1", source: "static", items: SAMPLE_CATALOG }),
    }
  }

  const url = "/editor/completions?test=i3-cooldown"
  const opts = { cooldownMs: 5_000, now: () => currentTime }

  // 1. ネットワーク例外で失敗 -> クールダウン開始
  assert.deepEqual(await fetchCompletionCatalog(url, simulatedFetch, opts), [])
  assert.equal(calls, 1)

  // 2. クールダウン期間中の連続呼び出しでは fetch が発火しない
  currentTime += 1_000
  assert.deepEqual(await fetchCompletionCatalog(url, simulatedFetch, opts), [])
  currentTime += 3_999
  assert.deepEqual(await fetchCompletionCatalog(url, simulatedFetch, opts), [])
  assert.equal(calls, 1)

  // 3. クールダウン経過後に再試行し、不正ペイロード（items 非配列）も失敗クールダウン扱いとなる
  mode = "invalid_payload"
  currentTime += 1
  assert.deepEqual(await fetchCompletionCatalog(url, simulatedFetch, opts), [])
  assert.equal(calls, 2)

  currentTime += 4_999
  assert.deepEqual(await fetchCompletionCatalog(url, simulatedFetch, opts), [])
  assert.equal(calls, 2)

  // 4. 次のクールダウン経過後に正常応答へ回復し、以後は永続キャッシュされる
  mode = "ok"
  currentTime += 1
  const recovered = await fetchCompletionCatalog(url, simulatedFetch, opts)
  assert.equal(calls, 3)
  assert.equal(recovered.length, SAMPLE_CATALOG.length)

  currentTime += 60_000
  const cached = await fetchCompletionCatalog(url, simulatedFetch, opts)
  assert.equal(calls, 3)
  assert.equal(cached.length, SAMPLE_CATALOG.length)
})

test("M-1: initPrologCompletion は event.detail.monaco / monacoLoader を優先解決し、取得失敗時は警告ログを出力する", async () => {
  const prevWindow = globalThis.window
  const prevMonaco = globalThis.monaco

  const listeners = new Map()
  globalThis.window = {
    addEventListener(name, fn) {
      listeners.set(name, fn)
    },
    removeEventListener(name, fn) {
      if (listeners.get(name) === fn) listeners.delete(name)
    },
  }
  delete globalThis.monaco

  try {
    // 1. monaco API が取得できない場合は警告を出して安全に null を返す
    const warnings = []
    const logger = { warn: (msg) => warnings.push(msg) }
    const listener = initPrologCompletion({
      logger,
      fetchImpl: async () => ({
        ok: true,
        json: async () => ({ items: SAMPLE_CATALOG }),
      }),
    })
    assert.ok(typeof listener === "function")

    const model = createMockModel("foo.")
    const editorObj = {
      path: "main.pl",
      standalone_code_editor: { getModel: () => model },
    }
    const missingResult = listener({
      target: { dataset: { completionsUrl: "/editor/completions?m1-miss" } },
      detail: { editor: editorObj },
    })
    assert.equal(missingResult, null)
    assert.equal(warnings.length, 1)

    // 2. event.detail.monaco が渡されれば globalThis.monaco なしでも接続できる
    const { monaco: detailMonaco, getState: getDetailState } = createMockMonaco()
    const detailState = listener({
      target: { dataset: { completionsUrl: "/editor/completions?m1-detail" } },
      detail: { monaco: detailMonaco, editor: editorObj },
    })
    assert.ok(detailState)
    await detailState.ready
    assert.equal(getDetailState().completionProvider !== null, true)

    // 3. 対象外エディタ（.txt 等）では警告を出さず静かに無視する
    const ignored = listener({
      target: { dataset: {} },
      detail: { editor: { path: "notes.txt", standalone_code_editor: { getModel: () => model } } },
    })
    assert.equal(ignored, null)
    assert.equal(warnings.length, 1)

    // 4. monacoLoader.init() 経由の非同期解決にも対応する
    resetCompletionState()
    const { monaco: loaderMonaco, getState: getLoaderState } = createMockMonaco()
    const loaderListener = initPrologCompletion({
      logger,
      monacoLoader: { init: async () => loaderMonaco },
      fetchImpl: async () => ({
        ok: true,
        json: async () => ({ items: SAMPLE_CATALOG }),
      }),
    })
    const asyncState = await loaderListener({
      target: { dataset: { completionsUrl: "/editor/completions?m1-loader" } },
      detail: { editor: editorObj },
    })
    assert.ok(asyncState)
    await asyncState.ready
    assert.equal(getLoaderState().completionProvider !== null, true)
  } finally {
    resetCompletionState()
    if (prevWindow === undefined) {
      delete globalThis.window
    } else {
      globalThis.window = prevWindow
    }
    if (prevMonaco === undefined) {
      delete globalThis.monaco
    } else {
      globalThis.monaco = prevMonaco
    }
  }
})

test("Monarch は Unicode 変数・引用内の数値エスケープと倍化引用符・各種数値を区切る", () => {
  const { monaco, getState } = createMockMonaco()
  registerPrologLanguage(monaco, DEFAULT_LANGUAGE_ID)
  const { unicode, tokenizer } = getState().monarchProvider
  assert.equal(unicode, true)
  // Monarch と同じく、登録パターンを先頭固定で再コンパイルして順番に適用する。
  const rules = tokenizer.root.map(([pattern, token]) => [
    new RegExp("^(?:" + pattern.source + ")", unicode ? "u" : ""), token,
  ])
  function firstToken(text) {
    for (const [pattern, token] of rules) {
      const match = text.match(pattern)
      if (match) return [token, match[0]]
    }
  }
  for (const name of ["Γ", "Ａ", "Ä", "ǅ値", "𐐀変数", "X𐐀"]) {
    assert.deepEqual(firstToken(name + ","), ["variable", name])
  }
  for (const q of ["'", '"', "`"]) {
    for (const body of ["\\x41\\", "\\101\\", "a" + q + q + "b", "\\" + q]) {
      const quoted = q + body + q
      assert.deepEqual(firstToken(quoted + ", Y = " + q + "b" + q), ["string", quoted])
    }
  }
  for (const num of ["0xFF", "0o77", "0b10", "1.0e-5", "1E+3", "4.5", "12", "16'ff"]) {
    assert.deepEqual(firstToken(num + "."), ["number", num])
  }
})

test("R-1b: ISO 基数付き整数リテラルと全角空白がスキャナ・抽出・Monarch トークナイザで正しく扱われる", () => {
  // 1. クォート内誤認防止（16'ff / 2'1010 / 36'zZ / 02'10 の後でも通常コード扱い）
  assert.equal(isInsideCommentOrQuote("X is 16'ff, foo"), false)
  assert.equal(isInsideCommentOrQuote("X is 2'1010 + 8'77 + 36'zZ, foo"), false)
  assert.equal(isInsideCommentOrQuote("X is 02'10, foo"), false)

  // 無効桁・範囲外基数・識別子直後の数字クォートは通常クォート開始として扱う
  assert.equal(isInsideCommentOrQuote("X = 10'abc"), true)
  assert.equal(isInsideCommentOrQuote("X = 16'gg"), true)
  assert.equal(isInsideCommentOrQuote("X = foo16'ff"), true)
  assert.equal(isInsideCommentOrQuote("X = 1'0"), true)
  assert.equal(isInsideCommentOrQuote("X = 37'a"), true)

  // 2. 節頭部に基数リテラルのみを含む述語や後続の use_module が正しく抽出される
  const code = [
    "mask(16'ff) :- write('ok').",
    "flags(2'1010, 8'77) :- true.",
    ":- use_module(library(lists)).",
  ].join("\n")

  const userPreds = extractUserDefinedPredicates(code).map((p) => p.indicator)
  assert.deepEqual(userPreds, ["mask/1", "flags/2"])
  assert.deepEqual([...extractImportedModules(code)], ["lists"])

  // 3. Monarch トークナイザに全角空白と基数リテラル規則が登録される
  const { monaco, getState } = createMockMonaco()
  assert.equal(registerPrologLanguage(monaco, DEFAULT_LANGUAGE_ID), true)
  const rootRules = getState().monarchProvider.tokenizer.root

  const whiteRule = rootRules.find(([, token]) => token === "white")
  assert.ok(whiteRule)
  assert.equal("　 ".match(whiteRule[0])?.[0], "　 ")

  const radixIndex = rootRules.findIndex(([pattern]) => pattern === PROLOG_RADIX_INTEGER_PATTERN)
  const decimalIndex = rootRules.findIndex(
    ([pattern, token]) => token === "number" && pattern.test("123")
  )
  assert.ok(radixIndex !== -1 && decimalIndex !== -1 && radixIndex < decimalIndex)

  const matchStart = (s) => {
    const m = s.match(PROLOG_RADIX_INTEGER_PATTERN)
    return m && m.index === 0 ? m[0] : null
  }
  assert.equal(matchStart("16'ff+1"), "16'ff")
  assert.equal(matchStart("2'1010."), "2'1010")
  assert.equal(matchStart("36'zZ"), "36'zZ")
  assert.equal(matchStart("02'10"), "02'10")
  assert.equal(matchStart("10'abc%'"), null)
  assert.equal(matchStart("16'gg'"), null)
  assert.equal(matchStart("1'0"), null)
  assert.equal(matchStart("37'a"), null)
})
