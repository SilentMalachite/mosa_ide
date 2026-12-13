import test from "node:test"
import assert from "node:assert/strict"

import {
  DEFAULT_LANGUAGE_ID,
  attachPrologCompletion,
  buildCompletionItems,
  detectCompletionContext,
  extractUserDefinedPredicates,
  initPrologCompletion,
  isPrologIdentCodePoint,
  resetCompletionState,
} from "../../assets/js/prolog_completion.js"
import {
  DIAGNOSTICS_CLEARED_EVENT,
  DIAGNOSTICS_CLEAR_REQUESTED_EVENT,
  DIAGNOSTICS_MARKER_OWNER,
  applyPrologDiagnostics,
  attachPrologLanguageFeatures,
  buildHoverContents,
  clearPrologDiagnostics,
  disposePrologLanguageFeatures,
  extractPredicateTargetAtPosition,
  extractUserPredicateDefinitions,
  findDefinitionsAtPosition,
  initPrologDiagnosticsListener,
  normalizeDiagnosticsToMonacoMarkers,
  resolveHoverItems,
  resetLanguageFeaturesState,
  revealDiagnosticPosition,
} from "../../assets/js/prolog_language_features.js"

const SAMPLE_CATALOG = [
  {
    name: "!",
    arity: 0,
    indicator: "!/0",
    kind: "control",
    module: null,
    signature: "!",
    snippet: "!",
    detail: "カット",
    documentation: "バックトラックの選択点を破棄します。",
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
    signature: "dynamic(PredicateIndicator)",
    snippet: "dynamic(${1:pred}/${2:1})",
    detail: "動的述語宣言ディレクティブ",
    documentation: "述語を動的述語として宣言します。",
  },
  {
    name: "append",
    arity: 2,
    indicator: "append/2",
    kind: "stdlib",
    module: "lists",
    signature: "append(ListOfLists, List)",
    snippet: "append(${1:ListOfLists}, ${2:List})",
    detail: "標準ライブラリ (lists)",
    documentation: "リストのリストを平坦化して連結します。",
  },
  {
    name: "append",
    arity: 3,
    indicator: "append/3",
    kind: "stdlib",
    module: "lists",
    signature: "append(List1, List2, List1And2)",
    snippet: "append(${1:List1}, ${2:List2}, ${3:List1And2})",
    detail: "標準ライブラリ (lists)",
    documentation: "2 つのリストを連結します。",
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
    documentation: "要素がリストに含まれるか判定します。",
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
    documentation: "リスト操作ユーティリティを提供します。",
  },
  {
    name: "write",
    arity: 1,
    indicator: "write/1",
    kind: "builtin",
    module: null,
    signature: "write(Term)",
    snippet: "write(${1:Term})",
    detail: "組み込み述語",
    documentation: "現在の出力ストリームへ項を書き出します。",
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
    documentation: "モジュール mod の否定述語です。",
  },
]

function createMockModel(text, { uri = "inmemory://main.pl", versionId = 1 } = {}) {
  let currentText = text
  let currentVersion = versionId
  let getValueCalls = 0

  const getLines = () => currentText.split("\n")

  return {
    uri,
    getLanguageId: () => DEFAULT_LANGUAGE_ID,
    getVersionId: () => currentVersion,
    getLineCount: () => getLines().length,
    getLineContent: (lineNumber) => getLines()[lineNumber - 1] ?? "",
    getValue: () => {
      getValueCalls += 1
      return currentText
    },
    getValueInRange: ({
      startLineNumber,
      startColumn,
      endLineNumber,
      endColumn,
    }) => {
      const lines = getLines()
      if (startLineNumber === endLineNumber) {
        return (lines[startLineNumber - 1] ?? "").slice(
          startColumn - 1,
          endColumn - 1
        )
      }
      const chunks = []
      chunks.push((lines[startLineNumber - 1] ?? "").slice(startColumn - 1))
      for (let ln = startLineNumber + 1; ln < endLineNumber; ln += 1) {
        chunks.push(lines[ln - 1] ?? "")
      }
      chunks.push((lines[endLineNumber - 1] ?? "").slice(0, endColumn - 1))
      return chunks.join("\n")
    },
    setValue: (nextText) => {
      currentText = nextText
      currentVersion += 1
    },
    getGetValueCalls: () => getValueCalls,
  }
}

function createMockMonaco() {
  const registered = {
    languages: [],
    completions: [],
    hovers: [],
    definitions: [],
    disposedCount: 0,
  }

  const monaco = {
    languages: {
      CompletionItemKind: {
        Method: 0,
        Function: 1,
        Module: 8,
        Operator: 11,
        Keyword: 17,
      },
      CompletionItemInsertTextRule: { InsertAsSnippet: 4 },
      getLanguages: () => registered.languages,
      register: (lang) => registered.languages.push(lang),
      setLanguageConfiguration: () => {},
      setMonarchTokensProvider: () => {},
      registerCompletionItemProvider: (languageId, provider) => {
        registered.completions.push({ languageId, provider })
        return {
          dispose: () => {
            registered.disposedCount += 1
          },
        }
      },
      registerHoverProvider: (languageId, provider) => {
        registered.hovers.push({ languageId, provider })
        return {
          dispose: () => {
            registered.disposedCount += 1
          },
        }
      },
      registerDefinitionProvider: (languageId, provider) => {
        registered.definitions.push({ languageId, provider })
        return {
          dispose: () => {
            registered.disposedCount += 1
          },
        }
      },
    },
    editor: {
      setModelLanguage: () => {},
    },
  }

  return { monaco, registered }
}

test("カーソル下述語・アリティ（単一行／複数行／インジケータ）・モジュール修飾・日本語述語を正確に抽出すること", () => {
  const code = [
    ":- use_module(library(lists)).",
    ":- dynamic(親/2).",
    "親(太郎, 次郎).",
    "query :-",
    "    append([1, 2],",
    "           [3, 4],",
    "           Result),",
    "    lists:member(1, Result),",
    "    mod:\\+(fail),",
    "    !,",
    "    親(太郎, X).",
  ].join("\n")

  const model = createMockModel(code)

  // library(lists) 内のライブラリ名
  const libTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 1,
    column: 25,
  })
  assert.equal(libTarget.name, "lists")
  assert.equal(libTarget.contextKind, "library")
  assert.equal(libTarget.arity, null)

  // :- dynamic(親/2). のディレクティブ名とインジケータ
  const dirTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 2,
    column: 6,
  })
  assert.equal(dirTarget.name, "dynamic")
  assert.equal(dirTarget.contextKind, "directive")
  assert.equal(dirTarget.arity, 1)

  const indTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 2,
    column: 12,
  })
  assert.equal(indTarget.name, "親")
  assert.equal(indTarget.arity, 2)

  // 複数行呼び出し append/3
  const multiLineTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 5,
    column: 7,
  })
  assert.equal(multiLineTarget.name, "append")
  assert.equal(multiLineTarget.arity, 3)

  // lists:member/2 のモジュール修飾呼び出し
  const qualifiedTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 8,
    column: 13,
  })
  assert.equal(qualifiedTarget.name, "member")
  assert.equal(qualifiedTarget.moduleName, "lists")
  assert.equal(qualifiedTarget.contextKind, "module_qualified")
  assert.equal(qualifiedTarget.arity, 2)

  // lists:member のモジュール名側
  const modPrefixTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 8,
    column: 7,
  })
  assert.equal(modPrefixTarget.name, "lists")
  assert.equal(modPrefixTarget.contextKind, "module_prefix")

  // mod:\+(fail) の記号述語
  const symTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 9,
    column: 10,
  })
  assert.equal(symTarget.name, "\\+")
  assert.equal(symTarget.moduleName, "mod")
  assert.equal(symTarget.arity, 1)

  // カット !
  const cutTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 10,
    column: 5,
  })
  assert.equal(cutTarget.name, "!")
  assert.equal(cutTarget.arity, null)

  // 日本語述語 親/2 と変数 X の抑止
  const jaTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 11,
    column: 5,
  })
  assert.equal(jaTarget.name, "親")
  assert.equal(jaTarget.arity, 2)

  const varTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 11,
    column: 11,
  })
  assert.equal(varTarget, null)
})

test("Unicode 大文字・タイトルケースの変数は補完、ホバー、述語の定義抽出から除く", () => {
  for (const name of ["Γ", "Ａ", "Ä", "ǅ値", "𐐀"]) {
    const code = name + "(1)."
    assert.deepEqual(extractUserDefinedPredicates(code), [])
    assert.deepEqual(extractUserPredicateDefinitions(code), [])
    assert.equal(extractPredicateTargetAtPosition(createMockModel(code), {
      lineNumber: 1, column: 1,
    }), null)
    assert.equal(detectCompletionContext("p(" + name, "p(" + name).type, "suppressed")
  }
  assert.deepEqual(extractUserDefinedPredicates("γ(Γ).").map(item => item.name), ["γ"])
})

test("改行後のルール本体と文頭のディレクティブを補完・ホバー・定義ジャンプで区別する", () => {
  const head = "parent(a, b).\ngrandparent(X, Z) % .\n  /* . */\n"
  const code = head + "  :- parent(X, Z)."
  const model = createMockModel(code)
  const position = { lineNumber: 4, column: 8 }
  const target = extractPredicateTargetAtPosition(model, position)
  assert.equal(target.contextKind, "general")
  const hover = resolveHoverItems({
    target, catalogItems: SAMPLE_CATALOG, userDefinitions: extractUserPredicateDefinitions(code),
  })
  assert.equal(hover[0].name, "parent")
  assert.deepEqual(findDefinitionsAtPosition(model, position).map(loc => loc.range.startLineNumber), [1])
  for (const prefix of ["  :- ", "  :- par"]) {
    assert.equal(detectCompletionContext(head + prefix, prefix).type, "general")
  }
  for (const before of ["q('.')\n", "X =.. \n", "p(0'.)\n"]) {
    assert.equal(detectCompletionContext(before + ":- par", ":- par").type, "general")
  }
  const directive = "p(a)./* . */\n% comment\n  :- /* . */ dynamic(p/1)."
  assert.equal(detectCompletionContext(directive.split("dynamic")[0] + "dy", "  :- /* . */ dy").type, "directive")
  assert.equal(extractPredicateTargetAtPosition(createMockModel(directive), {
    lineNumber: 3, column: 16,
  }).contextKind, "directive")
})

test("コメント・クォート内の識別子および区切り記号ではホバー・定義対象を返さないこと", () => {
  const code = [
    "% member(X, Y) in line comment",
    "/* append(A, B, C) in block comment */",
    "show :- write('member(1, [1])'), write(\"append(a, b, c)\").",
  ].join("\n")

  const model = createMockModel(code)

  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 1, column: 5 }),
    null
  )
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 2, column: 6 }),
    null
  )
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 3, column: 18 }),
    null
  )
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 3, column: 43 }),
    null
  )
  // `:-` や `.` は非対象
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 3, column: 6 }),
    null
  )
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 3, column: 58 }),
    null
  )
})

test("演算子直後の lists:member は空白がなくても同名のローカル述語と区別する", () => {
  for (const start of ["run :- ", "run:-", "run:-true->", "run:- \\+", "run:-/* comment */"]) {
    const beforeCursor = start + "lists:mem"
    assert.deepEqual(detectCompletionContext(beforeCursor, beforeCursor), {
      type: "module_qualified",
      moduleName: "lists",
      prefix: "mem",
    })

    const code = "member(_, _) :- fail.\n" + start + "lists:member(1, [1])."
    const model = createMockModel(code)
    const position = { lineNumber: 2, column: beforeCursor.length + 1 }
    const target = extractPredicateTargetAtPosition(model, position)
    const hover = resolveHoverItems({
      target,
      catalogItems: SAMPLE_CATALOG,
      userDefinitions: extractUserPredicateDefinitions(code),
    })
    assert.deepEqual(hover.map(item => item.module), ["lists"])
    assert.deepEqual(findDefinitionsAtPosition(model, position), [])
  }
})

test("引数の閉じ忘れは文末で打ち切り、次の節の閉じ括弧を取り込まない", () => {
  const code = [
    "broken(a.",
    "next(X).",
    ").",
    "valid(1.5, 0'. , '. ', /* . */ X =.. [a]).",
  ].join("\n")
  for (const extract of [extractUserDefinedPredicates, extractUserPredicateDefinitions]) {
    assert.deepEqual(extract(code).map(item => item.indicator), ["next/1", "valid/4"])
  }
})

test("空白やコメントを挟んだモジュール修飾も補完・ホバー・定義ジャンプで区別する", () => {
  for (const qualifier of ["lists : ", "lists /* module */:/* goal */", "lists : % goal\n  "]) {
    const start = "member(_, _) :- fail.\nrun :- " + qualifier
    assert.deepEqual(detectCompletionContext(start, start.split("\n").at(-1)), {
      type: "module_qualified", moduleName: "lists", prefix: "",
    })
    const text = start + "mem"
    const lines = text.split("\n")
    const position = { lineNumber: lines.length, column: lines.at(-1).length }
    const model = createMockModel(text + "ber(1, [1]).")
    assert.deepEqual(detectCompletionContext(text, lines.at(-1)), {
      type: "module_qualified", moduleName: "lists", prefix: "mem",
    })
    assert.equal(extractPredicateTargetAtPosition(model, position).moduleName, "lists")
    const module = extractPredicateTargetAtPosition(model, { lineNumber: 2, column: 9 })
    assert.equal(module.contextKind, "module_prefix")
    assert.deepEqual(findDefinitionsAtPosition(model, position), [])
  }
  const symbolic = "mod /* module */:/* goal */\\+"
  assert.deepEqual(detectCompletionContext(symbolic, symbolic), {
    type: "module_qualified", moduleName: "mod", prefix: "\\+",
  })
  const goal = extractPredicateTargetAtPosition(createMockModel(symbolic + "(fail)."), {
    lineNumber: 1, column: symbolic.length,
  })
  assert.equal(goal.name, "\\+")
  assert.equal(goal.moduleName, "mod")
  assert.deepEqual(detectCompletionContext("mod : % goal\n =", " ="), {
    type: "module_qualified", moduleName: "mod", prefix: "=",
  })
  for (const text of [
    "run :- /* lists : */ mem",
    "run :- M : mem",
    "run :- lists :- mem",
    "run :- 0'a : mem",
    "run :- 0': mem",
  ]) {
    assert.equal(detectCompletionContext(text, text).type, "general")
  }
})

test("括弧の直前で標準ライブラリの引用アトムを補完しても引用符を落とさない", () => {
  const { monaco } = createMockMonaco()
  const catalogItems = [
    { name: "a-b", signature: "'a-b'(Arg1)", arity: 1, snippet: "'a-b'(${1:Arg1})" },
    { name: "a(b'c", signature: "'a(b''c'(Arg1)", arity: 1, snippet: "'a(b''c'(${1:Arg1})" },
    { name: "+", signature: "'+'(Arg1)", arity: 1, snippet: "'+'(${1:Arg1})" },
    { name: "Upper case", signature: "'Upper case'", arity: 0, snippet: "'Upper case'" },
    { name: "\\+", signature: "\\+(Goal)", arity: 1, snippet: "\\\\+(${1:Goal})" },
  ].map(item => ({ ...item, kind: "stdlib", module: "custom" }))
  const context = { type: "module_qualified", moduleName: "custom" }
  const items = buildCompletionItems({ catalogItems, monaco, context, charAfterCursor: "(" })
  assert.deepEqual(items.map(item => item.insertText), [
    "'a-b'", "'a(b''c'", "'+'", "'Upper case'", "\\+",
  ])
  assert.ok(items.every(item => item.insertTextRules === undefined))
  const snippets = buildCompletionItems({ catalogItems, monaco, context })
  assert.deepEqual(snippets.map(item => item.insertText), catalogItems.map(item => item.snippet))
})

test("HoverProvider が辞書キャッシュと WeakMap 解析を共有し、アリティ一致・日本語ユーザー述語・isTrusted: false を返すこと", async () => {
  resetCompletionState()
  resetLanguageFeaturesState()

  let fetchCalls = 0
  const fetchImpl = async () => {
    fetchCalls += 1
    return {
      ok: true,
      json: async () => ({ version: "test", source: "static", items: SAMPLE_CATALOG }),
    }
  }

  const code = [
    ":- use_module(library(lists)).",
    "親(alice, bob).",
    "親(bob, charlie).",
    "run(X) :- append([1], [2], X), 親(alice, bob), lists:member(1, X).",
  ].join("\n")

  const model = createMockModel(code)
  const { monaco, registered } = createMockMonaco()
  const editor = { getModel: () => model }

  const completionState = attachPrologCompletion({
    monaco,
    editor,
    completionsUrl: "/editor/completions",
    fetchImpl,
  })
  await completionState.ready

  assert.equal(registered.hovers.length, 1)
  assert.equal(registered.definitions.length, 1)

  const hoverProvider = registered.hovers[0].provider

  // 1. append/3 は append/2 ではなく append/3 のみに絞り込まれ、キャッシュ済みの辞書を参照する（再通信ゼロ）
  const appendHover = await hoverProvider.provideHover(model, {
    lineNumber: 4,
    column: 12,
  })
  assert.ok(appendHover)
  assert.equal(appendHover.contents.length, 1)
  assert.equal(appendHover.contents[0].isTrusted, false)
  assert.match(appendHover.contents[0].value, /append\/3/)
  assert.match(appendHover.contents[0].value, /インポート済み/)
  assert.equal(fetchCalls, 1)

  // 2. 日本語ユーザー定義述語 親/2 のホバーに両方の定義行 L2, L3 が表示される
  const jaHover = await hoverProvider.provideHover(model, {
    lineNumber: 4,
    column: 33,
  })
  assert.ok(jaHover)
  assert.equal(jaHover.contents[0].isTrusted, false)
  assert.match(jaHover.contents[0].value, /親\/2/)
  assert.match(jaHover.contents[0].value, /L2, L3/)
  assert.match(jaHover.contents[0].value, /親\(alice, bob\)/)

  // 同一モデル版数では WeakMap キャッシュにより getValue が再実行されないこと
  const callsAfterFirstAnalysis = model.getGetValueCalls()
  await hoverProvider.provideHover(model, { lineNumber: 4, column: 33 })
  assert.equal(model.getGetValueCalls(), callsAfterFirstAnalysis)

  // 3. lists:member/2 の修飾付きホバー
  const modHover = await hoverProvider.provideHover(model, {
    lineNumber: 4,
    column: 55,
  })
  assert.ok(modHover)
  assert.match(modHover.contents[0].value, /member\/2/)
  assert.match(modHover.contents[0].value, /標準ライブラリ \(lists/)

  resetCompletionState()
})

test("DefinitionProvider が複数節・別アリティ分離・日本語述語・DCG 規則の定義位置を正確に返すこと", () => {
  resetCompletionState()
  resetLanguageFeaturesState()

  const code = [
    "parent(alice, bob).",
    "parent(bob, charlie).",
    "parent(only_one).",
    "文(S) --> 名詞句(S).",
    "名詞句(taro) --> [taro].",
    "grandparent(X, Z) :-",
    "    parent(X, Y),",
    "    parent(Y, Z),",
    "    文(X, [taro], []).",
  ].join("\n")

  const model = createMockModel(code, { uri: "inmemory://demo.pl" })

  // parent/2 呼び出しからは L1, L2 のみ返し、L3 の parent/1 は混ぜない
  const defsParent2 = findDefinitionsAtPosition(model, {
    lineNumber: 7,
    column: 7,
  })
  assert.equal(defsParent2.length, 2)
  assert.deepEqual(
    defsParent2.map((loc) => ({
      uri: loc.uri,
      line: loc.range.startLineNumber,
      startCol: loc.range.startColumn,
      endCol: loc.range.endColumn,
    })),
    [
      { uri: "inmemory://demo.pl", line: 1, startCol: 1, endCol: 7 },
      { uri: "inmemory://demo.pl", line: 2, startCol: 1, endCol: 7 },
    ]
  )

  // DCG 文//1 を通常呼び出し 文/3（arity + 2）で呼んだ箇所から L4 へジャンプできること
  const defsDcg = findDefinitionsAtPosition(model, {
    lineNumber: 9,
    column: 5,
  })
  assert.equal(defsDcg.length, 1)
  assert.equal(defsDcg[0].range.startLineNumber, 4)
  assert.equal(defsDcg[0].range.startColumn, 1)

  // 外部モジュール修飾 `lists:parent(a, b)` ではバッファ内定義へ誤ジャンプしないこと
  model.setValue("parent(a, b).\nrun :- lists:parent(a, b).")
  const qualifiedDefs = findDefinitionsAtPosition(model, {
    lineNumber: 2,
    column: 15,
  })
  assert.deepEqual(qualifiedDefs, [])

  // モデル版数更新後に新しい定義が即座に反映されること
  const refreshedDefs = findDefinitionsAtPosition(model, {
    lineNumber: 1,
    column: 2,
  })
  assert.equal(refreshedDefs.length, 1)
  assert.equal(refreshedDefs[0].range.startLineNumber, 1)

  resetCompletionState()
})

test("定義ジャンプはアリティが分かる場合に同名の別述語へ移動しない", () => {
  const model = createMockModel("member(a).\nrun :- member(a, [a]).\nother :- member.")
  assert.deepEqual(findDefinitionsAtPosition(model, { lineNumber: 2, column: 10 }), [])
  assert.equal(findDefinitionsAtPosition(model, { lineNumber: 3, column: 11 }).length, 1)
})

test("同一 monaco・languageId への再接続時に HoverProvider / DefinitionProvider を多重登録せず、dispose で解放できること", () => {
  resetCompletionState()
  resetLanguageFeaturesState()

  const { monaco, registered } = createMockMonaco()
  const model = createMockModel("foo(1).\nbar :- foo(1).")
  const editor = { getModel: () => model }

  const first = attachPrologLanguageFeatures({
    monaco,
    editor,
    languageId: DEFAULT_LANGUAGE_ID,
    completionsUrl: "/editor/completions",
  })
  const second = attachPrologLanguageFeatures({
    monaco,
    editor,
    languageId: DEFAULT_LANGUAGE_ID,
    completionsUrl: "/editor/completions?v=2",
  })

  assert.equal(first, second)
  assert.equal(registered.hovers.length, 1)
  assert.equal(registered.definitions.length, 1)
  assert.equal(first.activeUrl, "/editor/completions?v=2")

  // dispose で両方の disposable が破棄され、再登録が可能になること
  assert.equal(disposePrologLanguageFeatures(monaco, DEFAULT_LANGUAGE_ID), true)
  assert.equal(registered.disposedCount, 2)

  attachPrologLanguageFeatures({
    monaco,
    editor,
    languageId: DEFAULT_LANGUAGE_ID,
  })
  assert.equal(registered.hovers.length, 2)
  assert.equal(registered.definitions.length, 2)

  resetLanguageFeaturesState()
})

test("extractUserPredicateDefinitions と buildHoverContents の境界ケース（コメント・クォート・バッククォート・上限）を安全に扱うこと", () => {
  const code = [
    "% ignored_in_comment(X).",
    "/* ignored_block(X) :- true. */",
    "foo('a, b', \"c)d\") :- true.",
    "bar.",
  ].join("\n")

  const defs = extractUserPredicateDefinitions(code)
  assert.deepEqual(
    defs.map((d) => ({ indicator: d.indicator, line: d.lineNumber })),
    [
      { indicator: "foo/2", line: 3 },
      { indicator: "bar/0", line: 4 },
    ]
  )

  const items = resolveHoverItems({
    target: { name: "append", arity: null, isDcgIndicator: false, moduleName: null, contextKind: "general" },
    catalogItems: SAMPLE_CATALOG,
    userDefinitions: [],
    importedModules: new Set(["lists"]),
  })
  // アリティ不明時は append/2, append/3 の両方を返す
  assert.equal(items.length, 2)

  // バッククォートを含むシグネチャでも Markdown コードスパンが壊れないこと
  const contents = buildHoverContents([
    {
      name: "`op`",
      arity: 1,
      indicator: "`op`/1",
      kind: "builtin",
      module: null,
      signature: "`op`(X)",
      documentation: "バッククォート記号テスト",
    },
  ])
  assert.equal(contents.length, 1)
  assert.equal(contents[0].isTrusted, false)
  assert.match(contents[0].value, /`` `op`\(X\) ``/)

  // 単一節ユーザー述語は `signature — indicator`、複数節は `indicator` を見出しにすること
  const singleClauseHover = buildHoverContents([
    {
      name: "親",
      arity: 2,
      indicator: "親/2",
      kind: "user",
      signature: "親(X, Y)",
      clauses: [{ lineNumber: 1, signature: "親(X, Y)" }],
    },
  ])
  assert.match(singleClauseHover[0].value, /^\*\*`親\(X, Y\)`\*\* — `親\/2`/)

  const multiClauseHover = buildHoverContents([
    {
      name: "親",
      arity: 2,
      indicator: "親/2",
      kind: "user",
      signature: "親(alice, bob)",
      clauses: [
        { lineNumber: 1, signature: "親(alice, bob)" },
        { lineNumber: 2, signature: "親(bob, charlie)" },
      ],
    },
  ])
  assert.match(multiClauseHover[0].value, /^\*\*`親\/2`\*\*\n/)
})

test("空白なしの隣接演算子・ブロックコメント境界・日本語識別子境界・サロゲートペアを正確に扱うこと", () => {
  // サロゲート符号単位自体は識別子文字とみなさないこと
  assert.equal(isPrologIdentCodePoint(0xd800), false)
  assert.equal(isPrologIdentCodePoint(0xdfff), false)
  assert.equal(isPrologIdentCodePoint("𠮷".codePointAt(0)), true)

  const code = [
    "run(X) :- X=..[f, 1], a=..b, 1+2, X+/* block */2.",
    "other :- マイlibrary(lists), dynamic(親/2あ).",
    "𠮷野(太郎).",
  ].join("\n")

  const model = createMockModel(code)

  // `X=..[f, 1]` の `X` 上は null、直後の `=` 上は左隣の変数 X に吸われず `=..` を返すこと
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 1, column: 11 }),
    null
  )
  const univAfterVar = extractPredicateTargetAtPosition(model, {
    lineNumber: 1,
    column: 12,
  })
  assert.ok(univAfterVar)
  assert.equal(univAfterVar.name, "=..")

  // `a=..b` の `=` 上は左隣のアトム `a` に誤爆せず `=..` を返すこと
  const univAfterAtom = extractPredicateTargetAtPosition(model, {
    lineNumber: 1,
    column: 24,
  })
  assert.ok(univAfterAtom)
  assert.equal(univAfterAtom.name, "=..")

  // `1+2` の `+` 上は左隣の数値 `1` に吸われず `+` を返すこと
  const plusAfterNum = extractPredicateTargetAtPosition(model, {
    lineNumber: 1,
    column: 31,
  })
  assert.ok(plusAfterNum)
  assert.equal(plusAfterNum.name, "+")

  // `X+/* block */2` の `+` は `/*` を巻き込まず `+` 単独になり、`/*` 先頭 `/` 上では null になること
  const plusBeforeComment = extractPredicateTargetAtPosition(model, {
    lineNumber: 1,
    column: 36,
  })
  assert.ok(plusBeforeComment)
  assert.equal(plusBeforeComment.name, "+")
  assert.equal(
    extractPredicateTargetAtPosition(model, { lineNumber: 1, column: 37 }),
    null
  )

  // `マイlibrary(lists)` の `lists` は library 文脈と誤認せず general になること
  const fakeLib = extractPredicateTargetAtPosition(model, {
    lineNumber: 2,
    column: 20,
  })
  assert.ok(fakeLib)
  assert.equal(fakeLib.name, "lists")
  assert.equal(fakeLib.contextKind, "general")

  // `親/2あ` は不正な日本語後続があるため `/2` インジケータと誤認しないこと
  const invalidInd = extractPredicateTargetAtPosition(model, {
    lineNumber: 2,
    column: 36,
  })
  assert.ok(invalidInd)
  assert.equal(invalidInd.name, "親")
  assert.equal(invalidInd.arity, null)

  // サロゲートペア `𠮷`（UTF-16 長 2）の下位サロゲート位置（column 2）でも識別子全体 `𠮷野` を抽出すること
  const surrogateTarget = extractPredicateTargetAtPosition(model, {
    lineNumber: 3,
    column: 2,
  })
  assert.ok(surrogateTarget)
  assert.equal(surrogateTarget.name, "𠮷野")
  assert.equal(surrogateTarget.arity, 1)
  assert.deepEqual(surrogateTarget.range, {
    startLineNumber: 3,
    startColumn: 1,
    endLineNumber: 3,
    endColumn: 4,
  })
})

test("診断の開始列・終了列とジャンプ位置をコードポイントから UTF-16 に変換する", () => {
  const model = createMockModel("a(😀, X :- Y.\nx𠮷b😀c")
  const raw = [
    { source: "consult", line: 1, column: 8, message: "予期しないトークン" },
    { source: "build", line: 2, column: 3, end_column: 5, message: "範囲" },
  ]
  const markers = normalizeDiagnosticsToMonacoMarkers(raw, model)
  assert.deepEqual(markers.map(m => [m.startColumn, m.endColumn]), [[9, 10], [4, 7]])
  const editor = { getModel: () => model }
  for (const [index, marker] of markers.entries()) {
    assert.deepEqual(revealDiagnosticPosition(editor, raw[index]), {
      lineNumber: marker.startLineNumber,
      column: marker.startColumn,
    })
  }
})

test("診断マーカーの正規化・サロゲート境界保護・行ジャンプ・編集時クリア・マウント前イベント保持が動作すること", () => {
  resetCompletionState()
  resetLanguageFeaturesState()

  const code = ["parent(a, b).", "𠮷(X :- Y.", "end_𠮷"].join("\n")
  const model = createMockModel(code)

  const appliedLog = []
  const monaco = {
    MarkerSeverity: { Error: 8, Warning: 4 },
    languages: {
      getLanguages: () => [{ id: DEFAULT_LANGUAGE_ID }],
      registerHoverProvider: () => ({ dispose() {} }),
      registerDefinitionProvider: () => ({ dispose() {} }),
    },
    editor: {
      setModelMarkers: (m, owner, markers) => {
        appliedLog.push({ model: m, owner, markers })
      },
      setModelLanguage: () => {},
    },
  }

  // 1. 行・列クランプ、warning/error マッピング、サロゲートペア幅（2 UTF-16 単位）、行末サロゲート後退の検証
  const normalized = normalizeDiagnosticsToMonacoMarkers(
    [
      {
        source: "consult",
        severity: "error",
        line: 2,
        column: 1, // 先頭の `𠮷` 全体（UTF-16 の列 1..3）をマーク
        end_column: null,
        message: "サロゲート先頭エラー",
      },
      {
        source: "build",
        severity: "warning",
        line: 4, // 末尾改行なしの EOF エラー（最終行 + 1）は最終行 L3 ("end_𠮷", UTF-16 長 6, maxCol 7) へ寄せる
        column: 999, // 行末サロゲート `𠮷` 1 文字分（col 5..7）へ後退
        end_column: null,
        message: "行末サロゲート警告",
      },
      {
        source: "consult",
        severity: "error",
        line: 99, // 最終行 + 1 を超える行は編集後のコードと食い違うため破棄する
        column: 1,
        end_column: null,
        message: "範囲外の行",
      },
    ],
    model,
    monaco
  )

  assert.deepEqual(normalized, [
    {
      severity: 8,
      startLineNumber: 2,
      startColumn: 1,
      endLineNumber: 2,
      endColumn: 3,
      message: "サロゲート先頭エラー",
      source: "mosa-ide (consult)",
    },
    {
      severity: 4,
      startLineNumber: 3,
      startColumn: 5,
      endLineNumber: 3,
      endColumn: 7,
      message: "行末サロゲート警告",
      source: "mosa-ide (build)",
    },
  ])

  // 2. Monaco エディタ非同期マウント前に届いた phx:prolog:diagnostics / phx:prolog:reveal_line を保持し、
  //    マウント時に自動適用・編集時にクリアすること
  const listeners = new Map()
  const prevWindow = globalThis.window
  globalThis.window = {
    addEventListener: (type, fn) => {
      const list = listeners.get(type) || []
      list.push(fn)
      listeners.set(type, list)
    },
    removeEventListener: (type, fn) => {
      const list = listeners.get(type) || []
      listeners.set(
        type,
        list.filter((item) => item !== fn)
      )
    },
    dispatchEvent: (ev) => {
      for (const fn of listeners.get(ev.type) || []) {
        fn(ev)
      }
    },
  }

  try {
    initPrologCompletion()
    initPrologDiagnosticsListener()

    // マウント前に診断イベントと行ジャンプイベントが先行到着
    globalThis.window.dispatchEvent({
      type: "phx:prolog:diagnostics",
      detail: {
        markers: [
          {
            source: "consult",
            severity: "error",
            line: 2,
            column: 1,
            message: "マウント前エラー",
          },
        ],
      },
    })
    globalThis.window.dispatchEvent({
      type: "phx:prolog:reveal_line",
      detail: { line: 2, column: 2 }, // 𠮷 の次の文字は UTF-16 で 3 列目
    })

    assert.equal(appliedLog.length, 0)

    let contentChangeHandler = null
    const editorActions = { revealed: null, position: null, focused: 0 }
    const editor = {
      getModel: () => model,
      onDidChangeModelContent: (cb) => {
        contentChangeHandler = cb
        return { dispose() {} }
      },
      revealLineInCenter: (ln) => {
        editorActions.revealed = ln
      },
      setPosition: (pos) => {
        editorActions.position = pos
      },
      focus: () => {
        editorActions.focused += 1
      },
    }

    attachPrologLanguageFeatures({ monaco, editor })

    // マウント完了と同時に保留マーカーと保留ジャンプが適用されること
    assert.equal(appliedLog.length, 1)
    assert.equal(appliedLog[0].owner, DIAGNOSTICS_MARKER_OWNER)
    assert.equal(appliedLog[0].markers.length, 1)
    assert.equal(appliedLog[0].markers[0].message, "マウント前エラー")
    assert.equal(editorActions.revealed, 2)
    assert.deepEqual(editorActions.position, { lineNumber: 2, column: 3 })
    assert.equal(editorActions.focused, 1)

    // エディタ編集開始でマーカーが自動クリアされ、再マウントしても古いマーカーが復活しないこと
    assert.equal(typeof contentChangeHandler, "function")
    contentChangeHandler()
    assert.equal(appliedLog.length, 2)
    assert.deepEqual(appliedLog[1].markers, [])

    let remountDisposeHandler = null
    const remountedEditor = {
      getModel: () => model,
      onDidChangeModelContent: () => ({ dispose() {} }),
      onDidDispose: (cb) => {
        remountDisposeHandler = cb
        return { dispose() {} }
      },
    }
    attachPrologLanguageFeatures({ monaco, editor: remountedEditor })
    assert.equal(appliedLog.length, 2)

    // マウント済みエディタで受信した診断は即座に消費され、編集せずにページ遷移（dispose → 新規マウント）しても古い赤波線が復活しないこと
    globalThis.window.dispatchEvent({
      type: "phx:prolog:diagnostics",
      detail: {
        markers: [
          {
            source: "consult",
            severity: "error",
            line: 1,
            column: 1,
            message: "遷移前セッションのエラー",
          },
        ],
      },
    })
    assert.equal(appliedLog.length, 3)
    assert.equal(appliedLog[2].markers.length, 1)

    assert.equal(typeof remountDisposeHandler, "function")
    remountDisposeHandler()

    const freshPageEditor = {
      getModel: () => model,
      onDidChangeModelContent: () => ({ dispose() {} }),
    }
    attachPrologLanguageFeatures({ monaco, editor: freshPageEditor })
    assert.equal(appliedLog.length, 3)

    // 直接 API の apply / clear / reveal も正常動作すること
    applyPrologDiagnostics(monaco, editor, [
      { source: "test", severity: "error", line: 1, column: 3, message: "失敗" },
    ])
    assert.equal(appliedLog.at(-1).markers.length, 1)
    clearPrologDiagnostics(monaco, editor)
    assert.deepEqual(appliedLog.at(-1).markers, [])
    assert.deepEqual(revealDiagnosticPosition(editor, { line: 1, column: 4 }), {
      lineNumber: 1,
      column: 4,
    })
  } finally {
    resetCompletionState()
    resetLanguageFeaturesState()
    if (prevWindow === undefined) {
      delete globalThis.window
    } else {
      globalThis.window = prevWindow
    }
  }
})

test("編集によるクリア要求の受理前に届いた古い診断を破棄し、保留した診断・行ジャンプは期限切れで破棄すること", () => {
  resetCompletionState()
  resetLanguageFeaturesState()

  const model = createMockModel(["a :- b.", "c :- d."].join("\n"))
  const appliedLog = []
  const monaco = {
    MarkerSeverity: { Error: 8, Warning: 4 },
    languages: {
      getLanguages: () => [{ id: DEFAULT_LANGUAGE_ID }],
      registerHoverProvider: () => ({ dispose() {} }),
      registerDefinitionProvider: () => ({ dispose() {} }),
    },
    editor: {
      setModelMarkers: (_m, _owner, markers) => appliedLog.push(markers),
      setModelLanguage: () => {},
    },
  }

  const listeners = new Map()
  const prevWindow = globalThis.window
  const realNow = Date.now
  let fakeNow = 1_000_000
  Date.now = () => fakeNow
  globalThis.window = {
    addEventListener: (type, fn) => {
      listeners.set(type, [...(listeners.get(type) || []), fn])
    },
    removeEventListener: (type, fn) => {
      listeners.set(
        type,
        (listeners.get(type) || []).filter((item) => item !== fn)
      )
    },
    dispatchEvent: (ev) => {
      for (const fn of listeners.get(ev.type) || []) fn(ev)
    },
  }
  const dispatch = (type, detail) =>
    globalThis.window.dispatchEvent({ type, detail })
  const marker = (message) => ({
    markers: [{ source: "consult", severity: "error", line: 1, column: 1, message }],
  })

  try {
    initPrologDiagnosticsListener()

    // 1. マウント前に保留した診断・行ジャンプは、期限（5 秒）を過ぎると適用しない
    dispatch("phx:prolog:diagnostics", marker("古い保留診断"))
    dispatch("phx:prolog:reveal_line", { line: 2, column: 1 })
    fakeNow += 5_000

    const editorActions = { focused: 0 }
    const editor = {
      getModel: () => model,
      onDidChangeModelContent: () => ({ dispose() {} }),
      revealLineInCenter: () => {},
      setPosition: () => {},
      focus: () => {
        editorActions.focused += 1
      },
    }
    attachPrologLanguageFeatures({ monaco, editor })
    assert.equal(appliedLog.length, 0)
    assert.equal(editorActions.focused, 0)

    // 2. クリア要求後、サーバー受理応答までに届いた非空の診断は破棄し、空配列（クリア）は適用する
    dispatch(DIAGNOSTICS_CLEAR_REQUESTED_EVENT)
    dispatch("phx:prolog:diagnostics", marker("編集前の実行結果"))
    assert.equal(appliedLog.length, 0)
    dispatch("phx:prolog:diagnostics", { markers: [] })
    assert.deepEqual(appliedLog.at(-1), [])

    // 3. 受理応答後に届いた診断（編集後の再実行結果）は適用する
    dispatch(DIAGNOSTICS_CLEARED_EVENT)
    dispatch("phx:prolog:diagnostics", marker("編集後の実行結果"))
    assert.equal(appliedLog.at(-1)[0].message, "編集後の実行結果")

    // 4. 受理応答が届かないままでも、上限時間を過ぎれば診断を再び受け付ける
    dispatch(DIAGNOSTICS_CLEAR_REQUESTED_EVENT)
    dispatch("phx:prolog:diagnostics", marker("抑止中"))
    assert.equal(appliedLog.at(-1)[0].message, "編集後の実行結果")
    fakeNow += 10_000
    dispatch("phx:prolog:diagnostics", marker("再接続後"))
    assert.equal(appliedLog.at(-1)[0].message, "再接続後")
  } finally {
    Date.now = realNow
    resetCompletionState()
    resetLanguageFeaturesState()
    if (prevWindow === undefined) {
      delete globalThis.window
    } else {
      globalThis.window = prevWindow
    }
  }
})

test("R-1b: 基数リテラルを含む節頭部の定義抽出および同一行後続ゴールの定義ジャンプが崩れない", () => {
  const code = [
    "helper(X) :- X > 0.",
    "mask(16'ff) :- helper(2'1010).",
  ].join("\n")

  const defs = extractUserPredicateDefinitions(code)
  assert.deepEqual(
    defs.map((d) => ({ indicator: d.indicator, line: d.lineNumber })),
    [
      { indicator: "helper/1", line: 1 },
      { indicator: "mask/1", line: 2 },
    ]
  )

  const model = createMockModel(code, { uri: "inmemory://radix.pl" })
  // 2 行目の `mask(16'ff) :- helper(2'1010).` 内の `helper` から 1 行目へジャンプできること
  const target = extractPredicateTargetAtPosition(model, { lineNumber: 2, column: 18 })
  assert.equal(target?.name, "helper")
  assert.equal(target?.arity, 1)

  const locations = findDefinitionsAtPosition(model, { lineNumber: 2, column: 18 })
  assert.equal(locations.length, 1)
  assert.equal(locations[0].range.startLineNumber, 1)
})
