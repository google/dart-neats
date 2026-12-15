HTML Sanitizer for Dart
=======================

Sanitizes HTML from an untrusted source, so that it can be embedded in a page
without running script (XSS) and with limited interference with the rest of
the page.

**Disclaimer:** This is not an officially supported Google product.

```dart
import 'package:sanitize_html/sanitize_html.dart' show sanitizeHtml;

void main() {
  print(sanitizeHtml('<a href="javascript:alert();">evil link</a>'));
  // Prints: <a>evil link</a>
}
```

Rules and rewriters are optional parameters; the default rules are
`RuleSet.gfm()`:

```dart
final safe = sanitizeHtml(
  untrusted,
  rewriters: [
    HtmlRewriter.prefixIds('user-content-'),
    HtmlRewriter.addLinkRel((href) => ['ugc', 'nofollow']),
  ],
);
```

## What is promised

1. **Every rule set**: a browser builds only the elements and attributes the
   rules kept. Nothing in the input can smuggle markup past the rules.
2. **`RuleSet()`**: no rule you can write lets content run script in the
   page's origin.
   * No `<script>`, event handler, `style` or `rel="opener"`.
   * URLs only `http`, `https`, `mailto` or relative.
   * An `<iframe>` only sandboxed, and with its own origin only from a
     host you name.
   * Must use `RuleSet.unsafe()` to escape these safeguards!
3. **RuleSet-based opinions**: how much content can interfere with the page
   is up to the rule set.
   * **`RuleSet.gfm()`**: content behaves like rendered Markdown. The
     allowlist of [html-pipeline][1] plus what [`package:markdown`][2] emits.
     * `id` only with the `user-content-` prefix.
     * `class` only `markdown-*`, names `package:markdown` emits, and
       `language-*` on `<code>`.
     * No `style` and no `target` attributes.
     * No form controls except a `<input type="checkbox">`.
   * **`RuleSet.html()`**: most of HTML, minus what reaches outside the
     content. The tables of Google's [safevalues][3].
     * No `id`, `name`, `class` or `style`.
     * No `<form>`, `<input>`, `<button>`, `<textarea>` or `<label>`.
     * No frames.
     * `target` only `_self` or `_blank`.
   * **Your own `RuleSet(...)`**: you choose what is kept, but cannot let unsafe
     content through.
   * **Your own `RuleSet.unsafe(...)`**: you choose what is kept, and can let
     unsafe content through.

The output has no comments, `<!DOCTYPE>` or `<![CDATA[` sections, and every
start tag is closed, at most 128 levels deep. A browser may still re-nest
misnested elements and add the `tbody`, `tr`, `colgroup` or `p` its parser
implies.

The output belongs in the content of an element such as `<div>` or `<body>`.
It is **not** safe inside an attribute value, `<script>`, `<style>`,
`<textarea>`, `<title>`, `<svg>`, `<math>`, or an XML document.


## Rules

A `RuleSet` says which elements are kept and, for each, which attributes and
values. An element without a rule is _unwrapped_: its tags are removed, its
content stays. An attribute without a rule is removed.

```dart
final rules = RuleSet.gfm()
    .union(RuleSet({
      'video': ElementRule(attributes: {
        'src': AttributeRule.url(),
        'controls': AttributeRule.any(),
      }),
    }))
    .withExemptions([ElementPattern.youtube()]);
```

 * `union` keeps what either rule set keeps, `without` drops elements, and
   `restrict` tightens the attributes of one element.
 * An `AttributeRule` keeps or drops a value; it never rewrites it.
 * An `ElementPattern` is an exemption: an element kept in one exact form,
   tried before the element's rule.
   * `ElementPattern.checkbox()`: `<input type="checkbox">`.
   * `ElementPattern.youtube()`: the YouTube player.
   * `ElementPattern.iframe(where: ..., sandbox: ...)`: a sandboxed frame
     without an origin of its own, enough for maps and document previews.
   * `ElementPattern.iframe(hostname: ..., where: ..., sandbox: ...)`: a
     sandboxed frame from one host, which may keep its own origin with
     `allow-same-origin`, as most players need.

`RuleSet(...)` throws on a rule that is unsafe, such as allowing `<script>`,
`on*`, or `href` attributes without `AttributeRule.url`.
`RuleSet.unsafe(...)` does not.

## Rewriters

An `HtmlRewriter` changes content before the rules see it, so it cannot add
anything the rules would not keep. Use one to add `rel="ugc"` to links,
prefix ids, drop class tokens or remove whole subtrees: `addLinkRel`,
`prefixIds`, `dropClasses`, `dropElements`, `rewriteAttributes`, or your own
`HtmlTokenSink`.

## How it works, and what is trusted

Most sanitizers try to recognize dangerous input, and so must model every
quirk of every HTML parser. This package only _writes_ output from a small
grammar in which text cannot become markup: never a raw `<` in text,
attribute values double-quoted with `"` escaped, names from a safe alphabet.
How the input was parsed does not matter.

```mermaid
flowchart LR
  input([untrusted HTML]) --> tokenizer
  subgraph untrusted [Untrusted]
    tokenizer[HtmlTokenizer] --> implied["impliedEndTags()"]
    implied --> rewriters[your rewriters]
  end
  subgraph trusted [Trusted]
    sanitizer["sanitizer(rules)"] --> writer[htmlWriter]
  end
  rewriters --> sanitizer
  writer --> output([sanitized HTML])
```

Everything between tokenizer and writer is an `HtmlRewriter`; `HtmlTokenizer`,
`HtmlTokenSink` and `htmlWriter` are exported too, for custom pipelines.

 * **Trusted**, where a bug can make output unsafe: the writer, the URL
   policy, the rules and their checks, and the sanitizer that applies them.
   [`doc/design.md`](doc/design.md) lists the files.
 * **Untrusted**, where a bug can make output uglier but never unsafe: the
   tokenizers and every rewriter before the sanitizer.

[1]: https://github.com/gjtorikian/html-pipeline/blob/c99d76dbfe817598387c371af342e25abdccd363/lib/html_pipeline/sanitization_filter.rb
[2]: https://pub.dev/packages/markdown
[3]: https://github.com/google/safevalues/blob/main/src/builders/html_sanitizer/sanitizer_table/default_sanitizer_table.ts
