// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

/// An exact form of an element, kept as an exemption.
///
/// A pattern is judged on the element as written, with its own rules, and
/// is never merged with another.
library;

import 'attribute_rule.dart';
import 'util/space_separated_tokens.dart';

/// An element kept in one exact form, as an exemption from the rules.
///
/// Matches a `tagName` element that has every attribute in `match`, each
/// passing its rule, judged on the element as written. It then keeps
/// those attributes and the ones in `attributes` that pass, nothing else.
/// Patterns are tried before the element's `ElementRule`; the first match
/// decides.
///
/// For elements acceptable only in one form, which per-attribute rules
/// cannot say:
///
/// ```dart
/// // An <input> only as a checkbox.
/// ElementPattern('input', match: {
///   'type': AttributeRule.where((v) => v == 'checkbox'),
/// }, attributes: {
///   'checked': AttributeRule.any(),
///   'disabled': AttributeRule.any(),
/// })
/// ```
///
/// A pattern is never merged with other rules: no `RuleSet.union` can make
/// the pattern above keep another `type`. Two acceptable forms are two
/// patterns.
///
/// Throws if an attribute is in both `match` and `attributes`.
final class ElementPattern {
  final String _tagName;
  final Map<String, AttributeRule> _match;
  final Map<String, AttributeRule> _attributes;
  final bool _isSandboxedIframe;

  ElementPattern(
    String tagName, {
    required Map<String, AttributeRule> match,
    Map<String, AttributeRule> attributes = const {},
  }) : this._(tagName, match, attributes, isSandboxedIframe: false);

  ElementPattern._(
    this._tagName,
    Map<String, AttributeRule> match,
    Map<String, AttributeRule> attributes, {
    required bool isSandboxedIframe,
  })  : _match = Map.unmodifiable(match),
        _attributes = Map.unmodifiable(attributes),
        _isSandboxedIframe = isSandboxedIframe {
    for (final name in attributes.keys) {
      if (match.containsKey(name)) {
        throw ArgumentError.value(name, 'attributes', 'is also in match');
      }
    }
  }

  /// `<input type="checkbox">` with optional `checked` and `disabled`: the
  /// one `<input>` that can neither be typed into nor submitted.
  factory ElementPattern.checkbox() => ElementPattern(
        'input',
        match: {'type': AttributeRule.where((value) => value == 'checkbox')},
        attributes: {
          'checked': AttributeRule.any(),
          'disabled': AttributeRule.any(),
        },
      );

  /// A sandboxed `<iframe>` whose `src` [where] accepts.
  ///
  /// The frame must have a `sandbox` attribute with no token outside
  /// [sandbox]. Authors rarely write `sandbox`; add it with
  /// `HtmlRewriter.rewriteAttributes` before the rules.
  ///
  /// Without [hostname] the frame may come from anywhere and its document
  /// never gets an origin of its own. [sandbox] may contain:
  ///
  ///  * `allow-scripts`
  ///  * `allow-forms`
  ///  * `allow-popups`
  ///  * `allow-popups-to-escape-sandbox`
  ///  * `allow-presentation`
  ///
  /// With [hostname], such as `player.vimeo.com`, the frame must come from
  /// `https://` that host on the default port, and [sandbox] may also
  /// contain `allow-same-origin`, which most players need.
  ///
  /// ```dart
  /// RuleSet.gfm().withExemptions([
  ///   ElementPattern.iframe(
  ///     where: (src) => src.host == 'www.openstreetmap.org',
  ///     sandbox: {'allow-scripts'},
  ///   ),
  ///   ElementPattern.iframe(
  ///     hostname: 'player.vimeo.com',
  ///     where: (src) => src.path.startsWith('/video/'),
  ///     sandbox: {'allow-scripts', 'allow-same-origin'},
  ///   ),
  /// ])
  /// ```
  ///
  /// > [!WARNING]
  /// > Never pass the host of the page that shows the content as [hostname]:
  /// > with `allow-scripts` and `allow-same-origin`, a frame from the page's
  /// > own origin can script the page.
  ///
  /// Keeps `width`, `height`, `title`, `loading` and `allowfullscreen`, but
  /// not:
  ///
  ///  * `allow`: delegates the host's permissions;
  ///  * `name`: catches the host's `target`s.
  ///
  /// Throws if:
  ///  * [hostname] is not a lowercase host name;
  ///  * [sandbox] contains a token not listed above;
  ///  * [sandbox] contains `allow-same-origin` and [hostname] is `null`.
  factory ElementPattern.iframe({
    String? hostname,
    required bool Function(Uri src) where,
    required Set<String> sandbox,
  }) {
    for (final token in sandbox) {
      if (token != 'allow-same-origin' &&
          !_opaqueOriginSandboxTokens.contains(token)) {
        throw ArgumentError.value(token, 'sandbox', 'is not allowed');
      }
    }
    if (hostname == null) {
      if (sandbox.contains('allow-same-origin')) {
        throw ArgumentError.value(
          'allow-same-origin',
          'sandbox',
          'requires a hostname',
        );
      }
      return ElementPattern._iframe(where, sandbox);
    }
    if (!_hostname.hasMatch(hostname)) {
      throw ArgumentError.value(hostname, 'hostname', 'is not a host name');
    }
    return ElementPattern._iframe(
      (src) => _isHttpsFrom(src, hostname) && where(src),
      sandbox,
    );
  }

  /// The YouTube player: a sandboxed `<iframe>` from
  /// `https://www.youtube.com/embed/` or
  /// `https://www.youtube-nocookie.com/embed/`.
  ///
  /// The frame must have a `sandbox` attribute with no token outside what
  /// the player needs:
  ///
  ///  * `allow-scripts`
  ///  * `allow-same-origin`
  ///  * `allow-popups`
  ///  * `allow-popups-to-escape-sandbox`
  ///
  /// Authors rarely write `sandbox`; add it before the rules:
  ///
  /// ```dart
  /// sanitizeHtml(
  ///   html,
  ///   rules: RuleSet.gfm().withExemptions([ElementPattern.youtube()]),
  ///   rewriters: [
  ///     HtmlRewriter.rewriteAttributes(
  ///       tagName: 'iframe',
  ///       (attributes) => attributes['sandbox'] = 'allow-scripts '
  ///           'allow-same-origin allow-popups allow-popups-to-escape-sandbox',
  ///     ),
  ///   ],
  /// )
  /// ```
  ///
  /// Keeps the attributes [ElementPattern.iframe] keeps. The player refuses
  /// to play on a page whose referrer policy is `no-referrer`.
  factory ElementPattern.youtube() => ElementPattern._iframe(
        (src) =>
            (_isHttpsFrom(src, 'www.youtube.com') ||
                _isHttpsFrom(src, 'www.youtube-nocookie.com')) &&
            src.path.startsWith('/embed/'),
        _youtubeSandboxTokens,
      );

  /// An `<iframe>` whose `src` [where] accepts and whose `sandbox` has no
  /// token outside [sandbox].
  factory ElementPattern._iframe(
    bool Function(Uri src) where,
    Set<String> sandbox,
  ) {
    final allowed = Set.of(sandbox);
    return ElementPattern._(
      'iframe',
      {
        'src': AttributeRule.url(where),
        'sandbox': AttributeRule.where(
          (value) => _tokens(value).every(allowed.contains),
        ),
      },
      {
        'allowfullscreen': const AttributeRule.any(),
        'height': const AttributeRule.any(),
        'loading': AttributeRule.where(const {'eager', 'lazy'}.contains),
        'title': const AttributeRule.any(),
        'width': const AttributeRule.any(),
      },
      isSandboxedIframe: true,
    );
  }
}

/// Sandbox tokens a frame from any origin may have.
///
/// Without `allow-same-origin` the frame's document has an opaque origin,
/// whatever it loads or navigates itself to, so none of these reach the
/// page. Never listed: `allow-top-navigation` and its variants, which let
/// the frame navigate the page.
const _opaqueOriginSandboxTokens = <String>{
  'allow-forms',
  'allow-popups',
  'allow-popups-to-escape-sandbox',
  'allow-presentation',
  'allow-scripts',
};

/// What the YouTube player needs, tested in Chrome 159.
const _youtubeSandboxTokens = <String>{
  // The player is a script,
  'allow-scripts',
  // which reads the caches and cookies of its own origin.
  'allow-same-origin',
  // "Watch on YouTube" opens a tab,
  'allow-popups',
  // which YouTube refuses to load while sandboxed.
  'allow-popups-to-escape-sandbox',
};

/// A host name as `Uri.host` reports it: lowercase labels separated by dots.
final _hostname = RegExp(r'^[a-z0-9-]+(\.[a-z0-9-]+)*$');

/// Whether [src] is an `https:` URL to [host] on the default port.
bool _isHttpsFrom(Uri src, String host) =>
    src.isScheme('https') && src.host == host && !src.hasPort;

/// Package-private operations on [ElementPattern]; not exported.
extension ElementPatternExtension on ElementPattern {
  /// The element this pattern applies to.
  String get tagName => _tagName;

  /// Attributes that must be present and pass their rule.
  Map<String, AttributeRule> get match => _match;

  /// Attributes kept when present and passing their rule.
  Map<String, AttributeRule> get attributes => _attributes;

  /// Whether this is an `<iframe>` built by [ElementPattern.iframe] or
  /// [ElementPattern.youtube], the frames a checked rule set accepts.
  bool get isSandboxedIframe => _isSandboxedIframe;

  /// Whether every attribute in [match] is present in [attributes] and
  /// passes.
  bool matches(Map<String, String> attributes) {
    for (final MapEntry(key: name, value: rule) in match.entries) {
      final value = attributes[name];
      if (value == null || !rule.keeps(value)) {
        return false;
      }
    }
    return true;
  }

  /// [attributes], which must match, with those this pattern does not keep
  /// removed.
  Map<String, String> apply(Map<String, String> attributes) {
    if (attributes.isEmpty) {
      return attributes;
    }
    attributes.removeWhere(
      (name, value) =>
          !match.containsKey(name) &&
          !(this.attributes[name]?.keeps(value) ?? false),
    );
    return attributes;
  }
}

/// The lowercased tokens of a space-separated [value].
Set<String> _tokens(String value) => {
      for (final token in value.split(asciiWhitespace))
        if (token.isNotEmpty) token.toLowerCase(),
    };
