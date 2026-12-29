import { basicSetup } from "codemirror";
import { EditorView, keymap } from "@codemirror/view";
import { EditorState, Compartment } from "@codemirror/state";
import { indentWithTab } from "@codemirror/commands";
import { indentUnit, StreamLanguage } from "@codemirror/language";
import { python } from "@codemirror/lang-python";
import { javascript } from "@codemirror/lang-javascript";
import { cpp } from "@codemirror/lang-cpp";
import { rust } from "@codemirror/lang-rust";
import { go } from "@codemirror/lang-go";
import { java } from "@codemirror/lang-java";
import { php } from "@codemirror/lang-php";
import { oneDark } from "@codemirror/theme-one-dark";
import { ruby } from "@codemirror/legacy-modes/mode/ruby";
import { lua } from "@codemirror/legacy-modes/mode/lua";
import { perl } from "@codemirror/legacy-modes/mode/perl";

const languages = {
  python: () => python(),
  "python-ds": () => python(),
  javascript: () => javascript(),
  c: () => cpp(),
  cpp: () => cpp(),
  "cpp-drogon": () => cpp(),
  rust: () => rust(),
  go: () => go(),
  java: () => java(),
  php: () => php(),
  ruby: () => StreamLanguage.define(ruby),
  lua: () => StreamLanguage.define(lua),
  perl: () => StreamLanguage.define(perl),
  // No first-party Nim mode exists; Python is the closest approximation
  // (same comment/string syntax, similar keywords).
  nim: () => python()
};

function langExtension(language) {
  return (languages[language] || languages.python)();
}

export function create(parent, options = {}) {
  const { doc = "", language = "python", onChange, cspNonce } = options;
  const langComp = new Compartment();
  const extensions = [
    basicSetup,
    keymap.of([indentWithTab]),
    indentUnit.of("    "),
    oneDark,
    langComp.of(langExtension(language)),
    // Tab indents, so a keyboard user has to be told how to get out.
    // The tabindex adds no stop: the text is already editable. It tells tools that check the page
    // that the scrolling area around it can be reached.
    EditorView.contentAttributes.of({ tabindex: "0", "aria-label": "Code. Tab indents; press Escape, then Tab, to leave the editor." }),
    EditorView.updateListener.of((update) => {
      if (update.docChanged && onChange) onChange();
    })
  ];
  if (cspNonce) extensions.push(EditorView.cspNonce.of(cspNonce));

  const view = new EditorView({
    state: EditorState.create({ doc, extensions }),
    parent
  });

  return {
    view,
    getValue: () => view.state.doc.toString(),
    setValue: (value) =>
      view.dispatch({
        changes: { from: 0, to: view.state.doc.length, insert: value }
      }),
    setLanguage: (language) =>
      view.dispatch({ effects: langComp.reconfigure(langExtension(language)) }),
    focus: () => view.focus()
  };
}
