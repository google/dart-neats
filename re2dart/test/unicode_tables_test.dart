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

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:re2dart/src/syntax/ast.dart';
import 'package:re2dart/src/third_party/unicode/unicode_tables.g.dart';
import 'package:test/test.dart';

// --- 5 surrogate-safe universe segments covering all 1,114,112 code points ---

final class _UniverseSegments {
  _UniverseSegments._(
    this.bmpLow,
    this.lead,
    this.trail,
    this.bmpHigh,
    this.astral,
  );

  factory _UniverseSegments.build() {
    final bmpLowUnits = Uint16List(0xD800);
    for (var i = 0; i < 0xD800; i++) {
      bmpLowUnits[i] = i;
    }
    final leadUnits = Uint16List(0x400);
    for (var i = 0; i < 0x400; i++) {
      leadUnits[i] = 0xD800 + i;
    }
    final trailUnits = Uint16List(0x400);
    for (var i = 0; i < 0x400; i++) {
      trailUnits[i] = 0xDC00 + i;
    }
    final bmpHighUnits = Uint16List(0x2000);
    for (var i = 0; i < 0x2000; i++) {
      bmpHighUnits[i] = 0xE000 + i;
    }
    final astralUnits = Uint16List(0x100000 * 2);
    var k = 0;
    for (var cp = 0x10000; cp < maxUnicodeCodePoint; cp++) {
      final v = cp - 0x10000;
      astralUnits[k++] = 0xD800 | (v >> 10);
      astralUnits[k++] = 0xDC00 | (v & 0x3FF);
    }
    return _UniverseSegments._(
      String.fromCharCodes(bmpLowUnits),
      String.fromCharCodes(leadUnits),
      String.fromCharCodes(trailUnits),
      String.fromCharCodes(bmpHighUnits),
      String.fromCharCodes(astralUnits),
    );
  }

  final String bmpLow; // [0x0000, 0xD800)
  final String lead; // [0xD800, 0xDC00)
  final String trail; // [0xDC00, 0xE000)
  final String bmpHigh; // [0xE000, 0x10000)
  final String astral; // [0x10000, 0x110000)

  /// Checks that [re] matches every single code point in [ranges] across all
  /// 5 surrogate-safe segments.
  bool matchesAllRanges(List<CodePointRange> ranges, RegExp re) {
    for (final r in ranges) {
      var s = r.start;
      final e = r.end;
      if (s < 0xD800) {
        final hi = e < 0xD800 ? e : 0xD800;
        if (!re.hasMatch(bmpLow.substring(s, hi))) {
          return false;
        }
        s = hi;
        if (s == e) {
          continue;
        }
      }
      if (s < 0xDC00) {
        final hi = e < 0xDC00 ? e : 0xDC00;
        if (!re.hasMatch(lead.substring(s - 0xD800, hi - 0xD800))) {
          return false;
        }
        s = hi;
        if (s == e) {
          continue;
        }
      }
      if (s < 0xE000) {
        final hi = e < 0xE000 ? e : 0xE000;
        if (!re.hasMatch(trail.substring(s - 0xDC00, hi - 0xDC00))) {
          return false;
        }
        s = hi;
        if (s == e) {
          continue;
        }
      }
      if (s < 0x10000) {
        final hi = e < 0x10000 ? e : 0x10000;
        if (!re.hasMatch(bmpHigh.substring(s - 0xE000, hi - 0xE000))) {
          return false;
        }
        s = hi;
        if (s == e) {
          continue;
        }
      }
      if (s < e) {
        if (!re.hasMatch(
          astral.substring((s - 0x10000) * 2, (e - 0x10000) * 2),
        )) {
          return false;
        }
      }
    }
    return true;
  }
}

final _UniverseSegments _segments = _UniverseSegments.build();

int get _workerCount => Platform.numberOfProcessors.clamp(1, 8);

/// Verifies a list of `(expr, lookupName, lookupValue)` properties in parallel
/// across isolates by checking BOTH `^\p{$expr}+$` on `ranges` AND
/// `^\P{$expr}+$` on `complementRanges(ranges)` across all 1,114,112 code
/// points.
Future<List<String>> _verifyPropertiesParallel(
  List<(String expr, String name, String? value)> props,
) async {
  final workers = _workerCount.clamp(1, props.length);
  final buckets = List<List<(String, String, String?)>>.generate(
    workers,
    (_) => <(String, String, String?)>[],
  );
  for (var i = 0; i < props.length; i++) {
    buckets[i % workers].add(props[i]);
  }

  final results = await Future.wait<List<String>>([
    for (final bucket in buckets)
      Isolate.run(() {
        final seg = _UniverseSegments.build();
        final failures = <String>[];
        for (final (expr, name, value) in bucket) {
          final ranges = lookupUnicodeProperty(name, value);
          if (ranges == null) {
            failures.add('Missing table entry for $expr');
            continue;
          }
          final posRe = RegExp('^\\p{$expr}+\$', unicode: true);
          if (!seg.matchesAllRanges(ranges, posRe)) {
            failures.add('Positive mismatch on \\p{$expr}');
            continue;
          }
          final comp = complementRanges(ranges);
          if (comp.isNotEmpty) {
            final negRe = RegExp('^\\P{$expr}+\$', unicode: true);
            if (!seg.matchesAllRanges(comp, negRe)) {
              failures.add('Complement mismatch on \\P{$expr}');
            }
          }
        }
        return failures;
      }),
  ]);
  return [for (final list in results) ...list];
}

// --- Complete Unicode 17.0.0 alias specifications ---

const List<String> _atomicGcNames = <String>[
  'Cc',
  'Cf',
  'Cn',
  'Co',
  'Cs',
  'Ll',
  'Lm',
  'Lo',
  'Lt',
  'Lu',
  'Mc',
  'Me',
  'Mn',
  'Nd',
  'Nl',
  'No',
  'Pc',
  'Pd',
  'Pe',
  'Pf',
  'Pi',
  'Po',
  'Ps',
  'Sc',
  'Sk',
  'Sm',
  'So',
  'Zl',
  'Zp',
  'Zs',
];

const Map<String, List<String>> _gcDerivedGroups = <String, List<String>>{
  'C': <String>['Cc', 'Cf', 'Cn', 'Co', 'Cs'],
  'L': <String>['Ll', 'Lm', 'Lo', 'Lt', 'Lu'],
  'LC': <String>['Ll', 'Lt', 'Lu'],
  'M': <String>['Mc', 'Me', 'Mn'],
  'N': <String>['Nd', 'Nl', 'No'],
  'P': <String>['Pc', 'Pd', 'Pe', 'Pf', 'Pi', 'Po', 'Ps'],
  'S': <String>['Sc', 'Sk', 'Sm', 'So'],
  'Z': <String>['Zl', 'Zp', 'Zs'],
};

const Map<String, List<String>> _gcAllAliases = <String, List<String>>{
  'C': <String>['C', 'Other'],
  'Cc': <String>['Cc', 'Control', 'cntrl'],
  'Cf': <String>['Cf', 'Format'],
  'Cn': <String>['Cn', 'Unassigned'],
  'Co': <String>['Co', 'Private_Use'],
  'Cs': <String>['Cs', 'Surrogate'],
  'L': <String>['L', 'Letter'],
  'LC': <String>['LC', 'Cased_Letter'],
  'Ll': <String>['Ll', 'Lowercase_Letter'],
  'Lm': <String>['Lm', 'Modifier_Letter'],
  'Lo': <String>['Lo', 'Other_Letter'],
  'Lt': <String>['Lt', 'Titlecase_Letter'],
  'Lu': <String>['Lu', 'Uppercase_Letter'],
  'M': <String>['M', 'Mark', 'Combining_Mark'],
  'Mc': <String>['Mc', 'Spacing_Mark'],
  'Me': <String>['Me', 'Enclosing_Mark'],
  'Mn': <String>['Mn', 'Nonspacing_Mark'],
  'N': <String>['N', 'Number'],
  'Nd': <String>['Nd', 'Decimal_Number', 'digit'],
  'Nl': <String>['Nl', 'Letter_Number'],
  'No': <String>['No', 'Other_Number'],
  'P': <String>['P', 'Punctuation', 'punct'],
  'Pc': <String>['Pc', 'Connector_Punctuation'],
  'Pd': <String>['Pd', 'Dash_Punctuation'],
  'Pe': <String>['Pe', 'Close_Punctuation'],
  'Pf': <String>['Pf', 'Final_Punctuation'],
  'Pi': <String>['Pi', 'Initial_Punctuation'],
  'Po': <String>['Po', 'Other_Punctuation'],
  'Ps': <String>['Ps', 'Open_Punctuation'],
  'S': <String>['S', 'Symbol'],
  'Sc': <String>['Sc', 'Currency_Symbol'],
  'Sk': <String>['Sk', 'Modifier_Symbol'],
  'Sm': <String>['Sm', 'Math_Symbol'],
  'So': <String>['So', 'Other_Symbol'],
  'Z': <String>['Z', 'Separator'],
  'Zl': <String>['Zl', 'Line_Separator'],
  'Zp': <String>['Zp', 'Paragraph_Separator'],
  'Zs': <String>['Zs', 'Space_Separator'],
};

const Map<String, List<String>> _binaryAllAliases = <String, List<String>>{
  'ASCII': <String>['ASCII'],
  'ASCII_Hex_Digit': <String>['AHex', 'ASCII_Hex_Digit'],
  'Alphabetic': <String>['Alpha', 'Alphabetic'],
  'Any': <String>['Any'],
  'Assigned': <String>['Assigned'],
  'Bidi_Control': <String>['Bidi_C', 'Bidi_Control'],
  'Bidi_Mirrored': <String>['Bidi_M', 'Bidi_Mirrored'],
  'Case_Ignorable': <String>['CI', 'Case_Ignorable'],
  'Cased': <String>['Cased'],
  'Changes_When_Casefolded': <String>['CWCF', 'Changes_When_Casefolded'],
  'Changes_When_Casemapped': <String>['CWCM', 'Changes_When_Casemapped'],
  'Changes_When_Lowercased': <String>['CWL', 'Changes_When_Lowercased'],
  'Changes_When_Titlecased': <String>['CWT', 'Changes_When_Titlecased'],
  'Changes_When_Uppercased': <String>['CWU', 'Changes_When_Uppercased'],
  'Dash': <String>['Dash'],
  'Default_Ignorable_Code_Point': <String>[
    'DI',
    'Default_Ignorable_Code_Point',
  ],
  'Deprecated': <String>['Dep', 'Deprecated'],
  'Diacritic': <String>['Dia', 'Diacritic'],
  'Emoji': <String>['Emoji'],
  'Emoji_Component': <String>['EComp', 'Emoji_Component'],
  'Emoji_Modifier': <String>['EMod', 'Emoji_Modifier'],
  'Emoji_Modifier_Base': <String>['EBase', 'Emoji_Modifier_Base'],
  'Emoji_Presentation': <String>['EPres', 'Emoji_Presentation'],
  'Extended_Pictographic': <String>['ExtPict', 'Extended_Pictographic'],
  'Extender': <String>['Ext', 'Extender'],
  'Grapheme_Base': <String>['Gr_Base', 'Grapheme_Base'],
  'Grapheme_Extend': <String>['Gr_Ext', 'Grapheme_Extend'],
  'Hex_Digit': <String>['Hex', 'Hex_Digit'],
  'IDS_Binary_Operator': <String>['IDSB', 'IDS_Binary_Operator'],
  'IDS_Trinary_Operator': <String>['IDST', 'IDS_Trinary_Operator'],
  'ID_Continue': <String>['IDC', 'ID_Continue'],
  'ID_Start': <String>['IDS', 'ID_Start'],
  'Ideographic': <String>['Ideo', 'Ideographic'],
  'Join_Control': <String>['Join_C', 'Join_Control'],
  'Logical_Order_Exception': <String>['LOE', 'Logical_Order_Exception'],
  'Lowercase': <String>['Lower', 'Lowercase'],
  'Math': <String>['Math'],
  'Noncharacter_Code_Point': <String>['NChar', 'Noncharacter_Code_Point'],
  'Pattern_Syntax': <String>['Pat_Syn', 'Pattern_Syntax'],
  'Pattern_White_Space': <String>['Pat_WS', 'Pattern_White_Space'],
  'Quotation_Mark': <String>['QMark', 'Quotation_Mark'],
  'Radical': <String>['Radical'],
  'Regional_Indicator': <String>['RI', 'Regional_Indicator'],
  'Sentence_Terminal': <String>['STerm', 'Sentence_Terminal'],
  'Soft_Dotted': <String>['SD', 'Soft_Dotted'],
  'Terminal_Punctuation': <String>['Term', 'Terminal_Punctuation'],
  'Unified_Ideograph': <String>['UIdeo', 'Unified_Ideograph'],
  'Uppercase': <String>['Upper', 'Uppercase'],
  'Variation_Selector': <String>['VS', 'Variation_Selector'],
  'White_Space': <String>['WSpace', 'White_Space', 'space'],
  'XID_Continue': <String>['XIDC', 'XID_Continue'],
  'XID_Start': <String>['XIDS', 'XID_Start'],
};

const Map<String, List<String>> _scriptAllAliases = <String, List<String>>{
  'Adlam': <String>['Adlm', 'Adlam'],
  'Ahom': <String>['Ahom'],
  'Anatolian_Hieroglyphs': <String>['Hluw', 'Anatolian_Hieroglyphs'],
  'Arabic': <String>['Arab', 'Arabic'],
  'Armenian': <String>['Armn', 'Armenian'],
  'Avestan': <String>['Avst', 'Avestan'],
  'Balinese': <String>['Bali', 'Balinese'],
  'Bamum': <String>['Bamu', 'Bamum'],
  'Bassa_Vah': <String>['Bass', 'Bassa_Vah'],
  'Batak': <String>['Batk', 'Batak'],
  'Bengali': <String>['Beng', 'Bengali'],
  'Beria_Erfe': <String>['Berf', 'Beria_Erfe'],
  'Bhaiksuki': <String>['Bhks', 'Bhaiksuki'],
  'Bopomofo': <String>['Bopo', 'Bopomofo'],
  'Brahmi': <String>['Brah', 'Brahmi'],
  'Braille': <String>['Brai', 'Braille'],
  'Buginese': <String>['Bugi', 'Buginese'],
  'Buhid': <String>['Buhd', 'Buhid'],
  'Canadian_Aboriginal': <String>['Cans', 'Canadian_Aboriginal'],
  'Carian': <String>['Cari', 'Carian'],
  'Caucasian_Albanian': <String>['Aghb', 'Caucasian_Albanian'],
  'Chakma': <String>['Cakm', 'Chakma'],
  'Cham': <String>['Cham'],
  'Cherokee': <String>['Cher', 'Cherokee'],
  'Chorasmian': <String>['Chrs', 'Chorasmian'],
  'Common': <String>['Zyyy', 'Common'],
  'Coptic': <String>['Copt', 'Coptic', 'Qaac'],
  'Cuneiform': <String>['Xsux', 'Cuneiform'],
  'Cypriot': <String>['Cprt', 'Cypriot'],
  'Cypro_Minoan': <String>['Cpmn', 'Cypro_Minoan'],
  'Cyrillic': <String>['Cyrl', 'Cyrillic'],
  'Deseret': <String>['Dsrt', 'Deseret'],
  'Devanagari': <String>['Deva', 'Devanagari'],
  'Dives_Akuru': <String>['Diak', 'Dives_Akuru'],
  'Dogra': <String>['Dogr', 'Dogra'],
  'Duployan': <String>['Dupl', 'Duployan'],
  'Egyptian_Hieroglyphs': <String>['Egyp', 'Egyptian_Hieroglyphs'],
  'Elbasan': <String>['Elba', 'Elbasan'],
  'Elymaic': <String>['Elym', 'Elymaic'],
  'Ethiopic': <String>['Ethi', 'Ethiopic'],
  'Garay': <String>['Gara', 'Garay'],
  'Georgian': <String>['Geor', 'Georgian'],
  'Glagolitic': <String>['Glag', 'Glagolitic'],
  'Gothic': <String>['Goth', 'Gothic'],
  'Grantha': <String>['Gran', 'Grantha'],
  'Greek': <String>['Grek', 'Greek'],
  'Gujarati': <String>['Gujr', 'Gujarati'],
  'Gunjala_Gondi': <String>['Gong', 'Gunjala_Gondi'],
  'Gurmukhi': <String>['Guru', 'Gurmukhi'],
  'Gurung_Khema': <String>['Gukh', 'Gurung_Khema'],
  'Han': <String>['Hani', 'Han'],
  'Hangul': <String>['Hang', 'Hangul'],
  'Hanifi_Rohingya': <String>['Rohg', 'Hanifi_Rohingya'],
  'Hanunoo': <String>['Hano', 'Hanunoo'],
  'Hatran': <String>['Hatr', 'Hatran'],
  'Hebrew': <String>['Hebr', 'Hebrew'],
  'Hiragana': <String>['Hira', 'Hiragana'],
  'Imperial_Aramaic': <String>['Armi', 'Imperial_Aramaic'],
  'Inherited': <String>['Zinh', 'Inherited', 'Qaai'],
  'Inscriptional_Pahlavi': <String>['Phli', 'Inscriptional_Pahlavi'],
  'Inscriptional_Parthian': <String>['Prti', 'Inscriptional_Parthian'],
  'Javanese': <String>['Java', 'Javanese'],
  'Kaithi': <String>['Kthi', 'Kaithi'],
  'Kannada': <String>['Knda', 'Kannada'],
  'Katakana': <String>['Kana', 'Katakana'],
  'Kawi': <String>['Kawi'],
  'Kayah_Li': <String>['Kali', 'Kayah_Li'],
  'Kharoshthi': <String>['Khar', 'Kharoshthi'],
  'Khitan_Small_Script': <String>['Kits', 'Khitan_Small_Script'],
  'Khmer': <String>['Khmr', 'Khmer'],
  'Khojki': <String>['Khoj', 'Khojki'],
  'Khudawadi': <String>['Sind', 'Khudawadi'],
  'Kirat_Rai': <String>['Krai', 'Kirat_Rai'],
  'Lao': <String>['Laoo', 'Lao'],
  'Latin': <String>['Latn', 'Latin'],
  'Lepcha': <String>['Lepc', 'Lepcha'],
  'Limbu': <String>['Limb', 'Limbu'],
  'Linear_A': <String>['Lina', 'Linear_A'],
  'Linear_B': <String>['Linb', 'Linear_B'],
  'Lisu': <String>['Lisu'],
  'Lycian': <String>['Lyci', 'Lycian'],
  'Lydian': <String>['Lydi', 'Lydian'],
  'Mahajani': <String>['Mahj', 'Mahajani'],
  'Makasar': <String>['Maka', 'Makasar'],
  'Malayalam': <String>['Mlym', 'Malayalam'],
  'Mandaic': <String>['Mand', 'Mandaic'],
  'Manichaean': <String>['Mani', 'Manichaean'],
  'Marchen': <String>['Marc', 'Marchen'],
  'Masaram_Gondi': <String>['Gonm', 'Masaram_Gondi'],
  'Medefaidrin': <String>['Medf', 'Medefaidrin'],
  'Meetei_Mayek': <String>['Mtei', 'Meetei_Mayek'],
  'Mende_Kikakui': <String>['Mend', 'Mende_Kikakui'],
  'Meroitic_Cursive': <String>['Merc', 'Meroitic_Cursive'],
  'Meroitic_Hieroglyphs': <String>['Mero', 'Meroitic_Hieroglyphs'],
  'Miao': <String>['Plrd', 'Miao'],
  'Modi': <String>['Modi'],
  'Mongolian': <String>['Mong', 'Mongolian'],
  'Mro': <String>['Mroo', 'Mro'],
  'Multani': <String>['Mult', 'Multani'],
  'Myanmar': <String>['Mymr', 'Myanmar'],
  'Nabataean': <String>['Nbat', 'Nabataean'],
  'Nag_Mundari': <String>['Nagm', 'Nag_Mundari'],
  'Nandinagari': <String>['Nand', 'Nandinagari'],
  'New_Tai_Lue': <String>['Talu', 'New_Tai_Lue'],
  'Newa': <String>['Newa'],
  'Nko': <String>['Nkoo', 'Nko'],
  'Nushu': <String>['Nshu', 'Nushu'],
  'Nyiakeng_Puachue_Hmong': <String>['Hmnp', 'Nyiakeng_Puachue_Hmong'],
  'Ogham': <String>['Ogam', 'Ogham'],
  'Ol_Chiki': <String>['Olck', 'Ol_Chiki'],
  'Ol_Onal': <String>['Onao', 'Ol_Onal'],
  'Old_Hungarian': <String>['Hung', 'Old_Hungarian'],
  'Old_Italic': <String>['Ital', 'Old_Italic'],
  'Old_North_Arabian': <String>['Narb', 'Old_North_Arabian'],
  'Old_Permic': <String>['Perm', 'Old_Permic'],
  'Old_Persian': <String>['Xpeo', 'Old_Persian'],
  'Old_Sogdian': <String>['Sogo', 'Old_Sogdian'],
  'Old_South_Arabian': <String>['Sarb', 'Old_South_Arabian'],
  'Old_Turkic': <String>['Orkh', 'Old_Turkic'],
  'Old_Uyghur': <String>['Ougr', 'Old_Uyghur'],
  'Oriya': <String>['Orya', 'Oriya'],
  'Osage': <String>['Osge', 'Osage'],
  'Osmanya': <String>['Osma', 'Osmanya'],
  'Pahawh_Hmong': <String>['Hmng', 'Pahawh_Hmong'],
  'Palmyrene': <String>['Palm', 'Palmyrene'],
  'Pau_Cin_Hau': <String>['Pauc', 'Pau_Cin_Hau'],
  'Phags_Pa': <String>['Phag', 'Phags_Pa'],
  'Phoenician': <String>['Phnx', 'Phoenician'],
  'Psalter_Pahlavi': <String>['Phlp', 'Psalter_Pahlavi'],
  'Rejang': <String>['Rjng', 'Rejang'],
  'Runic': <String>['Runr', 'Runic'],
  'Samaritan': <String>['Samr', 'Samaritan'],
  'Saurashtra': <String>['Saur', 'Saurashtra'],
  'Sharada': <String>['Shrd', 'Sharada'],
  'Shavian': <String>['Shaw', 'Shavian'],
  'Siddham': <String>['Sidd', 'Siddham'],
  'Sidetic': <String>['Sidt', 'Sidetic'],
  'SignWriting': <String>['Sgnw', 'SignWriting'],
  'Sinhala': <String>['Sinh', 'Sinhala'],
  'Sogdian': <String>['Sogd', 'Sogdian'],
  'Sora_Sompeng': <String>['Sora', 'Sora_Sompeng'],
  'Soyombo': <String>['Soyo', 'Soyombo'],
  'Sundanese': <String>['Sund', 'Sundanese'],
  'Sunuwar': <String>['Sunu', 'Sunuwar'],
  'Syloti_Nagri': <String>['Sylo', 'Syloti_Nagri'],
  'Syriac': <String>['Syrc', 'Syriac'],
  'Tagalog': <String>['Tglg', 'Tagalog'],
  'Tagbanwa': <String>['Tagb', 'Tagbanwa'],
  'Tai_Le': <String>['Tale', 'Tai_Le'],
  'Tai_Tham': <String>['Lana', 'Tai_Tham'],
  'Tai_Viet': <String>['Tavt', 'Tai_Viet'],
  'Tai_Yo': <String>['Tayo', 'Tai_Yo'],
  'Takri': <String>['Takr', 'Takri'],
  'Tamil': <String>['Taml', 'Tamil'],
  'Tangsa': <String>['Tnsa', 'Tangsa'],
  'Tangut': <String>['Tang', 'Tangut'],
  'Telugu': <String>['Telu', 'Telugu'],
  'Thaana': <String>['Thaa', 'Thaana'],
  'Thai': <String>['Thai'],
  'Tibetan': <String>['Tibt', 'Tibetan'],
  'Tifinagh': <String>['Tfng', 'Tifinagh'],
  'Tirhuta': <String>['Tirh', 'Tirhuta'],
  'Todhri': <String>['Todr', 'Todhri'],
  'Tolong_Siki': <String>['Tols', 'Tolong_Siki'],
  'Toto': <String>['Toto'],
  'Tulu_Tigalari': <String>['Tutg', 'Tulu_Tigalari'],
  'Ugaritic': <String>['Ugar', 'Ugaritic'],
  'Unknown': <String>['Zzzz', 'Unknown'],
  'Vai': <String>['Vaii', 'Vai'],
  'Vithkuqi': <String>['Vith', 'Vithkuqi'],
  'Wancho': <String>['Wcho', 'Wancho'],
  'Warang_Citi': <String>['Wara', 'Warang_Citi'],
  'Yezidi': <String>['Yezi', 'Yezidi'],
  'Yi': <String>['Yiii', 'Yi'],
  'Zanabazar_Square': <String>['Zanb', 'Zanabazar_Square'],
};

String _escapeRegexChar(int cp, {required bool unicode}) {
  if (unicode) {
    return '\\u{${cp.toRadixString(16)}}';
  }
  return '\\u${cp.toRadixString(16).padLeft(4, '0')}';
}

String _rangesToCharClass(
  List<CodePointRange> ranges, {
  required bool unicode,
}) {
  final buf = StringBuffer('[');
  for (final r in ranges) {
    if (r.length == 1) {
      buf.write(_escapeRegexChar(r.start, unicode: unicode));
    } else {
      buf
        ..write(_escapeRegexChar(r.start, unicode: unicode))
        ..write('-')
        ..write(_escapeRegexChar(r.end - 1, unicode: unicode));
    }
  }
  buf.write(']');
  return buf.toString();
}

/// Discovers ALL code points in `[0, maxCodePoint)` that have at least one
/// distinct fold partner under Dart VM `RegExp` using exact bit-slice
/// completeness (zero sampling, zero blind spots).
Future<Set<int>> _discoverAllUnicodeFoldParticipants() async {
  // 1. High bits b = 12..20 across the full universe [0, 0x110000).
  //    Each bit-slice has at most 136 contiguous 4,096-wide ranges.
  final highTasks = <(int bit, int side)>[
    for (var b = 12; b <= 20; b++) ...<(int, int)>[(b, 0), (b, 1)],
  ];
  final highWorkers = _workerCount.clamp(1, highTasks.length);
  final highBuckets = List<List<(int, int)>>.generate(
    highWorkers,
    (_) => <(int, int)>[],
  );
  for (var i = 0; i < highTasks.length; i++) {
    highBuckets[i % highWorkers].add(highTasks[i]);
  }

  final highFuture = Future.wait<Set<int>>([
    for (final bucket in highBuckets)
      Isolate.run(() {
        final seg = _UniverseSegments.build();
        final found = <int>{};
        for (final (bit, side) in bucket) {
          final mask = 1 << bit;
          final patRanges = <CodePointRange>[];
          final targetRanges = <CodePointRange>[];
          for (var block = 0; block < 272; block++) {
            final start = block << 12;
            final end = start + 4096;
            final bitVal = (start & mask) != 0 ? 1 : 0;
            if (bitVal == side) {
              patRanges.add(CodePointRange(start, end));
            } else {
              targetRanges.add(CodePointRange(start, end));
            }
          }
          final re = RegExp(
            _rangesToCharClass(normalizeRanges(patRanges), unicode: true),
            unicode: true,
            caseSensitive: false,
          );
          for (final r in normalizeRanges(targetRanges)) {
            _collectMatchesInRange(seg, r, re, found);
          }
        }
        return found;
      }),
  ]);

  // 2. Low bits b = 0..11 within each 4,096-wide block (excluding surrogates
  //    in block 0xD, checked explicitly below).
  const totalBlocks = 272;
  final lowWorkers = _workerCount;
  final lowFuture = Future.wait<Set<int>>([
    for (var w = 0; w < lowWorkers; w++)
      Isolate.run(() {
        final found = <int>{};
        for (var block = w; block < totalBlocks; block += lowWorkers) {
          final base = block << 12;
          // For block 0xD (0xD000..0xDFFF), only scan non-surrogate 0xD000..0xD7FF.
          final blockEnd = block == 0xD ? 0xD800 : base + 4096;
          for (var bit = 0; bit < 12; bit++) {
            final mask = 1 << bit;
            for (var side = 0; side < 2; side++) {
              final patBuf = StringBuffer('[');
              final targetBuf = StringBuffer();
              var cp = base;
              while (cp < blockEnd) {
                final bitVal = (cp & mask) != 0 ? 1 : 0;
                if (bitVal == side) {
                  final runStart = cp;
                  while (cp < blockEnd &&
                      (((cp & mask) != 0 ? 1 : 0) == side)) {
                    cp++;
                  }
                  if (cp - runStart == 1) {
                    patBuf.write(_escapeRegexChar(runStart, unicode: true));
                  } else {
                    patBuf
                      ..write(_escapeRegexChar(runStart, unicode: true))
                      ..write('-')
                      ..write(_escapeRegexChar(cp - 1, unicode: true));
                  }
                } else {
                  final runStart = cp;
                  while (cp < blockEnd &&
                      (((cp & mask) != 0 ? 1 : 0) != side)) {
                    cp++;
                  }
                  for (var x = runStart; x < cp; x++) {
                    targetBuf.writeCharCode(x);
                  }
                }
              }
              patBuf.write(']');
              final targetStr = targetBuf.toString();
              if (targetStr.isEmpty) {
                continue;
              }
              final re = RegExp(
                patBuf.toString(),
                unicode: true,
                caseSensitive: false,
              );
              for (final m in re.allMatches(targetStr)) {
                found.add(targetStr.substring(m.start, m.end).runes.single);
              }
            }
          }
        }
        return found;
      }),
  ]);

  final discovered = <int>{};
  for (final s in await highFuture) {
    discovered.addAll(s);
  }
  for (final s in await lowFuture) {
    discovered.addAll(s);
  }

  // 3. Explicit surrogate fold isolation check (0xD800..0xDFFF).
  final surRe = RegExp(
    r'[\u{d800}-\u{dfff}]',
    unicode: true,
    caseSensitive: false,
  );
  expect(surRe.hasMatch(_segments.bmpLow), isFalse);
  expect(surRe.hasMatch(_segments.bmpHigh), isFalse);
  expect(surRe.hasMatch(_segments.astral), isFalse);
  // Check intra-surrogate folds across lead (0xD800..0xDBFF) & trail (0xDC00..0xDFFF).
  expect(
    RegExp(
      r'[\u{d800}-\u{dbff}]',
      unicode: true,
      caseSensitive: false,
    ).hasMatch(_segments.trail),
    isFalse,
  );
  expect(
    RegExp(
      r'[\u{dc00}-\u{dfff}]',
      unicode: true,
      caseSensitive: false,
    ).hasMatch(_segments.lead),
    isFalse,
  );
  for (final (base, segStr) in <(int, String)>[
    (0xD800, _segments.lead),
    (0xDC00, _segments.trail),
  ]) {
    for (var bit = 0; bit < 10; bit++) {
      final mask = 1 << bit;
      for (var side = 0; side < 2; side++) {
        final patBuf = StringBuffer('[');
        final targetUnits = <int>[];
        for (var i = 0; i < 0x400; i++) {
          final cp = base + i;
          if (((i & mask) != 0 ? 1 : 0) == side) {
            patBuf.write(_escapeRegexChar(cp, unicode: true));
          } else {
            targetUnits.add(cp);
          }
        }
        patBuf.write(']');
        final re = RegExp(
          patBuf.toString(),
          unicode: true,
          caseSensitive: false,
        );
        expect(re.hasMatch(String.fromCharCodes(targetUnits)), isFalse);
      }
    }
    expect(segStr.length, 0x400);
  }

  return discovered;
}

void _collectMatchesInRange(
  _UniverseSegments seg,
  CodePointRange r,
  RegExp re,
  Set<int> out,
) {
  void scan(String slice) {
    for (final m in re.allMatches(slice)) {
      out.add(slice.substring(m.start, m.end).runes.single);
    }
  }

  var s = r.start;
  final e = r.end;
  if (s < 0xD800) {
    final hi = e < 0xD800 ? e : 0xD800;
    scan(seg.bmpLow.substring(s, hi));
    s = hi;
    if (s == e) {
      return;
    }
  }
  if (s < 0xDC00) {
    final hi = e < 0xDC00 ? e : 0xDC00;
    scan(seg.lead.substring(s - 0xD800, hi - 0xD800));
    s = hi;
    if (s == e) {
      return;
    }
  }
  if (s < 0xE000) {
    final hi = e < 0xE000 ? e : 0xE000;
    scan(seg.trail.substring(s - 0xDC00, hi - 0xDC00));
    s = hi;
    if (s == e) {
      return;
    }
  }
  if (s < 0x10000) {
    final hi = e < 0x10000 ? e : 0x10000;
    scan(seg.bmpHigh.substring(s - 0xE000, hi - 0xE000));
    s = hi;
    if (s == e) {
      return;
    }
  }
  if (s < e) {
    scan(seg.astral.substring((s - 0x10000) * 2, (e - 0x10000) * 2));
  }
}

/// Discovers ALL BMP code units in `[0, 0x10000)` that have at least one
/// distinct fold partner under legacy Dart VM `RegExp(..., unicode: false,
/// caseSensitive: false)` using exact bit-slice completeness.
Set<int> _discoverAllLegacyFoldParticipants() {
  final found = <int>{};
  final allBmpUnits = Uint16List(maxBmpCodeUnit);
  for (var i = 0; i < maxBmpCodeUnit; i++) {
    allBmpUnits[i] = i;
  }
  final allBmp = String.fromCharCodes(allBmpUnits);

  // High bits b = 10..15 across all 65,536 BMP code units.
  for (var bit = 10; bit <= 15; bit++) {
    final mask = 1 << bit;
    for (var side = 0; side < 2; side++) {
      final patRanges = <CodePointRange>[];
      final targetRanges = <CodePointRange>[];
      for (var block = 0; block < 64; block++) {
        final start = block << 10;
        final end = start + 1024;
        if (((start & mask) != 0 ? 1 : 0) == side) {
          patRanges.add(CodePointRange(start, end));
        } else {
          targetRanges.add(CodePointRange(start, end));
        }
      }
      final re = RegExp(
        _rangesToCharClass(normalizeRanges(patRanges), unicode: false),
        unicode: false,
        caseSensitive: false,
      );
      for (final r in normalizeRanges(targetRanges)) {
        final slice = allBmp.substring(r.start, r.end);
        for (final m in re.allMatches(slice)) {
          found.add(slice.codeUnitAt(m.start));
        }
      }
    }
  }

  // Low bits b = 0..9 within each 1,024-wide block.
  for (var block = 0; block < 64; block++) {
    final base = block << 10;
    final blockEnd = base + 1024;
    for (var bit = 0; bit < 10; bit++) {
      final mask = 1 << bit;
      for (var side = 0; side < 2; side++) {
        final patBuf = StringBuffer('[');
        final targetUnits = <int>[];
        var cu = base;
        while (cu < blockEnd) {
          final bitVal = (cu & mask) != 0 ? 1 : 0;
          if (bitVal == side) {
            final runStart = cu;
            while (cu < blockEnd && (((cu & mask) != 0 ? 1 : 0) == side)) {
              cu++;
            }
            if (cu - runStart == 1) {
              patBuf.write(_escapeRegexChar(runStart, unicode: false));
            } else {
              patBuf
                ..write(_escapeRegexChar(runStart, unicode: false))
                ..write('-')
                ..write(_escapeRegexChar(cu - 1, unicode: false));
            }
          } else {
            final runStart = cu;
            while (cu < blockEnd && (((cu & mask) != 0 ? 1 : 0) != side)) {
              cu++;
            }
            for (var x = runStart; x < cu; x++) {
              targetUnits.add(x);
            }
          }
        }
        patBuf.write(']');
        final targetStr = String.fromCharCodes(targetUnits);
        final re = RegExp(
          patBuf.toString(),
          unicode: false,
          caseSensitive: false,
        );
        for (final m in re.allMatches(targetStr)) {
          found.add(targetStr.codeUnitAt(m.start));
        }
      }
    }
  }

  return found;
}

/// Proves via 21-bit (`b = 0..20`, `side = 0..1`) bit-slice partitioning that
/// [fold] invents zero fold partners for any code point in [singletons].
///
/// Any two distinct code points `x != y` in `[0, 0x110000)` differ in at least
/// one bit `b` in `0..20`. Checking both `side == 0` and `side == 1` catches
/// bogus internal singleton-to-singleton folds (even asymmetric ones), any
/// cross-folding into participants, and any accidental astral folds in legacy
/// mode.
void _expectNoInternalFolds(
  List<CodePointRange> singletons,
  List<CodePointRange> Function(List<CodePointRange>) fold,
  String label,
) {
  for (var b = 0; b <= 20; b++) {
    final step = 1 << b;
    final lowMask = step - 1;
    for (var side = 0; side < 2; side++) {
      final slice = <CodePointRange>[];
      for (final r in singletons) {
        var cp = r.start;
        while (cp < r.end) {
          final blockEnd = (cp | lowMask) + 1;
          final runEnd = blockEnd < r.end ? blockEnd : r.end;
          if (((cp >> b) & 1) == side) {
            slice.add(CodePointRange(cp, runEnd));
          }
          cp = runEnd;
        }
      }
      final folded = fold(slice);
      var identical = folded.length == slice.length;
      if (identical) {
        for (var i = 0; i < slice.length; i++) {
          if (folded[i] != slice[i]) {
            identical = false;
            break;
          }
        }
      }
      if (!identical) {
        expect(
          folded,
          equals(slice),
          reason:
              '$label bit-slice ($b, $side) invented a fold partner for a '
              'singleton',
        );
      }
    }
  }
}

void main() {
  group('unicode_tables.g.dart metadata & API contracts', () {
    test('pins Unicode 17.0.0 version', () {
      expect(unicodeVersion, '17.0.0');
    });

    test('alias inventory counts match ECMA-262 / Dart 3.14 exactly', () {
      expect(_gcAllAliases.length, 38);
      expect(_gcAllAliases.values.expand((e) => e).toSet().length, 80);
      expect(_binaryAllAliases.length, 52);
      expect(_binaryAllAliases.values.expand((e) => e).toSet().length, 97);
      expect(_scriptAllAliases.length, 175);
      expect(_scriptAllAliases.values.expand((e) => e).toSet().length, 344);
    });

    test('lookupUnicodeProperty returns unmodifiable normalized lists', () {
      final samples = <List<CodePointRange>?>[
        lookupUnicodeProperty('Lu'),
        lookupUnicodeProperty('L'),
        lookupUnicodeProperty('ASCII'),
        lookupUnicodeProperty('Any'),
        lookupUnicodeProperty('Assigned'),
        lookupUnicodeProperty('White_Space'),
        lookupUnicodeProperty('Script', 'Latin'),
        lookupUnicodeProperty('Script_Extensions', 'Latin'),
        lookupUnicodeProperty('Script_Extensions', 'Sidetic'),
      ];
      for (final list in samples) {
        expect(list, isNotNull);
        expect(list, isNotEmpty);
        expect(
          () => list!.add(const CodePointRange(0, 1)),
          throwsUnsupportedError,
        );
        // Verify strictly sorted, disjoint, non-adjacent.
        for (var i = 1; i < list!.length; i++) {
          expect(list[i - 1].end, lessThan(list[i].start));
        }
      }
    });

    test('isUnicodeIdStart and isUnicodeIdContinue match ID_Start/ID_Continue', () {
      final idStart = lookupUnicodeProperty('ID_Start')!;
      final idContinue = lookupUnicodeProperty('ID_Continue')!;
      expect(isUnicodeIdStart(-1), isFalse);
      expect(isUnicodeIdStart(maxUnicodeCodePoint), isFalse);
      expect(isUnicodeIdContinue(-1), isFalse);
      expect(isUnicodeIdContinue(maxUnicodeCodePoint), isFalse);

      // ASCII & identifier boundary probes.
      expect(isUnicodeIdStart(0x41 /* A */), isTrue);
      expect(isUnicodeIdStart(0x7A /* z */), isTrue);
      expect(isUnicodeIdStart(0x24 /* $ */), isFalse);
      expect(isUnicodeIdStart(0x5F /* _ */), isFalse);
      expect(isUnicodeIdStart(0x30 /* 0 */), isFalse);
      expect(isUnicodeIdContinue(0x30 /* 0 */), isTrue);
      expect(isUnicodeIdContinue(0x5F /* _ */), isTrue);
      expect(isUnicodeIdContinue(0x24 /* $ */), isFalse);
      expect(isUnicodeIdContinue(0x2D /* - */), isFalse);
      // Unicode 15.1+ / 17.0 includes ZWNJ & ZWJ in ID_Continue (not ID_Start).
      expect(isUnicodeIdStart(0x200C /* ZWNJ */), isFalse);
      expect(isUnicodeIdStart(0x200D /* ZWJ */), isFalse);
      expect(isUnicodeIdContinue(0x200C /* ZWNJ */), isTrue);
      expect(isUnicodeIdContinue(0x200D /* ZWJ */), isTrue);

      // Unicode 17.0 new script characters (Sidetic, Tai Yo, Beria Erfe, Tolong Siki).
      expect(isUnicodeIdStart(0x10940), isTrue); // SIDETIC LETTER N01
      expect(isUnicodeIdStart(0x1E6C0), isTrue); // TAI YO LETTER LOW KO
      expect(
        isUnicodeIdStart(0x16EA0),
        isTrue,
      ); // BERIA ERFE CAPITAL LETTER ARKAB
      expect(isUnicodeIdStart(0x11DB0), isTrue); // TOLONG SIKI LETTER I

      // Exhaustive boundary check on every range endpoint of ID_Start & ID_Continue.
      for (final r in idStart) {
        expect(isUnicodeIdStart(r.start), isTrue);
        expect(isUnicodeIdStart(r.end - 1), isTrue);
        if (r.start > 0) {
          expect(isUnicodeIdStart(r.start - 1), isFalse);
        }
        if (r.end < maxUnicodeCodePoint) {
          expect(isUnicodeIdStart(r.end), isFalse);
        }
      }
      for (final r in idContinue) {
        expect(isUnicodeIdContinue(r.start), isTrue);
        expect(isUnicodeIdContinue(r.end - 1), isTrue);
        if (r.start > 0) {
          expect(isUnicodeIdContinue(r.start - 1), isFalse);
        }
        if (r.end < maxUnicodeCodePoint) {
          expect(isUnicodeIdContinue(r.end), isFalse);
        }
      }
    });
  });

  group('General_Category exhaustive parity (38 values, 80 aliases)', () {
    test(
      'all 30 atomic leaves partition [0, 0x110000) and match live RegExp',
      () async {
        final allLeafRanges = <CodePointRange>[];
        var totalCps = 0;
        for (final gc in _atomicGcNames) {
          final ranges = lookupUnicodeProperty(gc)!;
          expect(
            ranges,
            isNotEmpty,
            reason: 'Atomic GC $gc should be non-empty',
          );
          for (final r in ranges) {
            totalCps += r.length;
            allLeafRanges.add(r);
          }
        }
        expect(totalCps, maxUnicodeCodePoint);
        expect(
          normalizeRanges(allLeafRanges),
          equals(const <CodePointRange>[
            CodePointRange(0, maxUnicodeCodePoint),
          ]),
        );

        final props = <(String, String, String?)>[
          for (final gc in _atomicGcNames) (gc, gc, null),
        ];
        expect(await _verifyPropertiesParallel(props), isEmpty);
      },
    );

    test(
      'all 8 derived GC groups equal unions of leaves and match live RegExp',
      () async {
        for (final entry in _gcDerivedGroups.entries) {
          final combined = normalizeRanges([
            for (final member in entry.value) ...lookupUnicodeProperty(member)!,
          ]);
          expect(lookupUnicodeProperty(entry.key), equals(combined));
        }

        final props = <(String, String, String?)>[
          for (final group in _gcDerivedGroups.keys) (group, group, null),
        ];
        expect(await _verifyPropertiesParallel(props), isEmpty);
      },
    );

    test(
      'all 80 GC aliases match in standalone, gc=, and General_Category= forms',
      () {
        for (final entry in _gcAllAliases.entries) {
          final canonicalRanges = lookupUnicodeProperty(entry.key)!;
          for (final alias in entry.value) {
            expect(lookupUnicodeProperty(alias), equals(canonicalRanges));
            expect(lookupUnicodeProperty('gc', alias), equals(canonicalRanges));
            expect(
              lookupUnicodeProperty('General_Category', alias),
              equals(canonicalRanges),
            );
            // Verify live Dart 3.14 RegExp accepts all 3 forms.
            expect(() => RegExp('\\p{$alias}', unicode: true), returnsNormally);
            expect(
              () => RegExp('\\p{gc=$alias}', unicode: true),
              returnsNormally,
            );
            expect(
              () => RegExp('\\p{General_Category=$alias}', unicode: true),
              returnsNormally,
            );
          }
        }
        // Explicit 3rd-alias spotlight checks.
        expect(
          lookupUnicodeProperty('cntrl'),
          equals(lookupUnicodeProperty('Cc')),
        );
        expect(
          lookupUnicodeProperty('Combining_Mark'),
          equals(lookupUnicodeProperty('M')),
        );
        expect(
          lookupUnicodeProperty('digit'),
          equals(lookupUnicodeProperty('Nd')),
        );
        expect(
          lookupUnicodeProperty('punct'),
          equals(lookupUnicodeProperty('P')),
        );
      },
    );

    test('surrogates 0xD800..0xDFFF parity on Cs, C, Cn, Assigned, Any', () {
      final cs = lookupUnicodeProperty('Cs')!;
      final c = lookupUnicodeProperty('C')!;
      final cn = lookupUnicodeProperty('Cn')!;
      final assigned = lookupUnicodeProperty('Assigned')!;
      final any = lookupUnicodeProperty('Any')!;

      expect(
        cs,
        equals(const <CodePointRange>[CodePointRange(0xD800, 0xE000)]),
      );
      final assignedCount = assigned.fold<int>(0, (s, r) => s + r.length);
      expect(assignedCount, 299382);
      expect(any.fold<int>(0, (s, r) => s + r.length), maxUnicodeCodePoint);

      for (final sur in <int>[0xD800, 0xDBFF, 0xDC00, 0xDFFF]) {
        final s = String.fromCharCode(sur);
        expect(rangesContain(cs, sur), isTrue);
        expect(rangesContain(c, sur), isTrue);
        expect(rangesContain(cn, sur), isFalse);
        expect(rangesContain(assigned, sur), isTrue);
        expect(rangesContain(any, sur), isTrue);

        expect(RegExp(r'^\p{Cs}$', unicode: true).hasMatch(s), isTrue);
        expect(RegExp(r'^\p{C}$', unicode: true).hasMatch(s), isTrue);
        expect(RegExp(r'^\p{Cn}$', unicode: true).hasMatch(s), isFalse);
        expect(RegExp(r'^\p{Assigned}$', unicode: true).hasMatch(s), isTrue);
        expect(RegExp(r'^\p{Any}$', unicode: true).hasMatch(s), isTrue);
      }

      // Valid astral pair U+1F600 is So / Assigned / Any, NOT Cs or Cn.
      const emoji = '\uD83D\uDE00';
      expect(rangesContain(cs, 0x1F600), isFalse);
      expect(rangesContain(assigned, 0x1F600), isTrue);
      expect(RegExp(r'^\p{Cs}$', unicode: true).hasMatch(emoji), isFalse);
      expect(RegExp(r'^\p{Assigned}$', unicode: true).hasMatch(emoji), isTrue);
    });
  });

  group('Binary properties exhaustive parity (52 properties, 97 aliases)', () {
    test(
      'all 52 binary properties match live Dart 3.14 RegExp across all 1,114,112 CPs',
      () async {
        final props = <(String, String, String?)>[
          for (final name in _binaryAllAliases.keys) (name, name, null),
        ];
        expect(await _verifyPropertiesParallel(props), isEmpty);
      },
    );

    test(
      'all 97 binary aliases return identical ranges and compile in live RegExp',
      () {
        for (final entry in _binaryAllAliases.entries) {
          final canonical = lookupUnicodeProperty(entry.key)!;
          for (final alias in entry.value) {
            expect(lookupUnicodeProperty(alias), equals(canonical));
            expect(() => RegExp('\\p{$alias}', unicode: true), returnsNormally);
          }
        }
        // 3rd alias 'space' for White_Space.
        expect(
          lookupUnicodeProperty('space'),
          equals(lookupUnicodeProperty('White_Space')),
        );
        expect(
          lookupUnicodeProperty(
            'White_Space',
          )!.fold<int>(0, (s, r) => s + r.length),
          25,
        );
        expect(
          lookupUnicodeProperty('ASCII'),
          equals(const <CodePointRange>[CodePointRange(0, 0x80)]),
        );
      },
    );
  });

  group(
    'Script & Script_Extensions exhaustive parity (175 values, 344 aliases)',
    () {
      test(
        'all 175 Scripts partition [0, 0x110000) and match live RegExp',
        () async {
          final allScriptRanges = <CodePointRange>[];
          var totalCps = 0;
          for (final script in _scriptAllAliases.keys) {
            final ranges = lookupUnicodeProperty('Script', script)!;
            expect(ranges, isNotEmpty);
            for (final r in ranges) {
              totalCps += r.length;
              allScriptRanges.add(r);
            }
          }
          expect(totalCps, maxUnicodeCodePoint);
          expect(
            normalizeRanges(allScriptRanges),
            equals(const <CodePointRange>[
              CodePointRange(0, maxUnicodeCodePoint),
            ]),
          );

          final props = <(String, String, String?)>[
            for (final s in _scriptAllAliases.keys) ('Script=$s', 'Script', s),
          ];
          expect(await _verifyPropertiesParallel(props), isEmpty);
        },
      );

      test(
        'all 175 Script_Extensions match live Dart 3.14 RegExp across all 1,114,112 CPs',
        () async {
          final props = <(String, String, String?)>[
            for (final s in _scriptAllAliases.keys)
              ('Script_Extensions=$s', 'Script_Extensions', s),
          ];
          expect(await _verifyPropertiesParallel(props), isEmpty);
        },
      );

      test(
        'all 344 Script aliases work in sc/Script/scx/Script_Extensions and fail standalone',
        () {
          for (final entry in _scriptAllAliases.entries) {
            final scRanges = lookupUnicodeProperty('Script', entry.key)!;
            final scxRanges = lookupUnicodeProperty(
              'Script_Extensions',
              entry.key,
            )!;
            for (final alias in entry.value) {
              expect(lookupUnicodeProperty('sc', alias), equals(scRanges));
              expect(lookupUnicodeProperty('Script', alias), equals(scRanges));
              expect(lookupUnicodeProperty('scx', alias), equals(scxRanges));
              expect(
                lookupUnicodeProperty('Script_Extensions', alias),
                equals(scxRanges),
              );
              // Standalone script name MUST be rejected!
              expect(lookupUnicodeProperty(alias), isNull);
              expect(
                () => RegExp('\\p{$alias}', unicode: true),
                throwsFormatException,
              );
            }
          }

          // 3rd aliases Qaac (Coptic) and Qaai (Inherited).
          expect(
            lookupUnicodeProperty('sc', 'Qaac'),
            equals(lookupUnicodeProperty('Script', 'Coptic')),
          );
          expect(
            lookupUnicodeProperty('scx', 'Qaai'),
            equals(lookupUnicodeProperty('Script_Extensions', 'Inherited')),
          );

          // Unicode 17.0 new scripts spotlight checks.
          expect(
            lookupUnicodeProperty(
              'sc',
              'Beria_Erfe',
            )!.fold<int>(0, (s, r) => s + r.length),
            50,
          );
          expect(
            lookupUnicodeProperty(
              'sc',
              'Sidetic',
            )!.fold<int>(0, (s, r) => s + r.length),
            26,
          );
          expect(
            lookupUnicodeProperty(
              'sc',
              'Tai_Yo',
            )!.fold<int>(0, (s, r) => s + r.length),
            55,
          );
          expect(
            lookupUnicodeProperty(
              'sc',
              'Tolong_Siki',
            )!.fold<int>(0, (s, r) => s + r.length),
            54,
          );

          // U+00B7 MIDDLE DOT: sc=Common, scx=Latin (NOT scx=Common!).
          expect(
            rangesContain(lookupUnicodeProperty('sc', 'Common')!, 0x00B7),
            isTrue,
          );
          expect(
            rangesContain(lookupUnicodeProperty('scx', 'Common')!, 0x00B7),
            isFalse,
          );
          expect(
            rangesContain(lookupUnicodeProperty('scx', 'Latin')!, 0x00B7),
            isTrue,
          );
        },
      );
    },
  );

  group('Strict property rejection parity with Dart 3.14 RegExp', () {
    test(
      'rejects CWKCF, Hrkt, v-flag string props, wrong case, whitespace, binary=val',
      () {
        const rejected = <(String name, String? value, String expr)>[
          // CWKCF rejected by Dart VM Irregexp.
          ('CWKCF', null, 'CWKCF'),
          (
            'Changes_When_NFKC_Casefolded',
            null,
            'Changes_When_NFKC_Casefolded',
          ),
          // Hrkt rejected in all script forms.
          ('sc', 'Hrkt', 'sc=Hrkt'),
          ('Script', 'Hrkt', 'Script=Hrkt'),
          ('scx', 'Hrkt', 'scx=Hrkt'),
          ('Script_Extensions', 'Hrkt', 'Script_Extensions=Hrkt'),
          ('sc', 'Katakana_Or_Hiragana', 'sc=Katakana_Or_Hiragana'),
          ('Script', 'Katakana_Or_Hiragana', 'Script=Katakana_Or_Hiragana'),
          ('Hrkt', null, 'Hrkt'),
          // All 7 ECMA-262 v-flag properties of strings.
          ('Basic_Emoji', null, 'Basic_Emoji'),
          ('Emoji_Keycap_Sequence', null, 'Emoji_Keycap_Sequence'),
          ('RGI_Emoji_Modifier_Sequence', null, 'RGI_Emoji_Modifier_Sequence'),
          ('RGI_Emoji_Flag_Sequence', null, 'RGI_Emoji_Flag_Sequence'),
          ('RGI_Emoji_Tag_Sequence', null, 'RGI_Emoji_Tag_Sequence'),
          ('RGI_Emoji_ZWJ_Sequence', null, 'RGI_Emoji_ZWJ_Sequence'),
          ('RGI_Emoji', null, 'RGI_Emoji'),
          // Unsupported UCD properties.
          ('IDSU', null, 'IDSU'),
          ('MCM', null, 'MCM'),
          ('PCM', null, 'PCM'),
          ('Gr_Link', null, 'Gr_Link'),
          ('Block', 'Basic_Latin', 'Block=Basic_Latin'),
          ('Age', '17.0', 'Age=17.0'),
          // Wrong casing.
          ('ascii', null, 'ascii'),
          ('any', null, 'any'),
          ('assigned', null, 'assigned'),
          ('lu', null, 'lu'),
          ('l', null, 'l'),
          ('letter', null, 'letter'),
          ('white_space', null, 'white_space'),
          ('GC', 'Lu', 'GC=Lu'),
          ('gc', 'lu', 'gc=lu'),
          ('general_category', 'Letter', 'general_category=Letter'),
          ('script', 'Latin', 'script=Latin'),
          ('Script', 'latin', 'Script=latin'),
          ('SC', 'Latn', 'SC=Latn'),
          ('scx', 'latn', 'scx=latn'),
          // Whitespace / hyphens / loose forms.
          (' L', null, ' L'),
          ('L ', null, 'L '),
          (' L ', null, ' L '),
          ('White-Space', null, 'White-Space'),
          ('WhiteSpace', null, 'WhiteSpace'),
          ('General-Category', 'L', 'General-Category=L'),
          // =value on binary properties.
          ('ASCII', 'Yes', 'ASCII=Yes'),
          ('ASCII', 'True', 'ASCII=True'),
          ('Emoji', 'Y', 'Emoji=Y'),
          ('White_Space', 'True', 'White_Space=True'),
          ('Assigned', 'Yes', 'Assigned=Yes'),
          ('Any', 'Yes', 'Any=Yes'),
          // Cross-category misuse.
          ('gc', 'Any', 'gc=Any'),
          ('gc', 'ASCII', 'gc=ASCII'),
          ('gc', 'Latin', 'gc=Latin'),
          ('sc', 'Lu', 'sc=Lu'),
          ('', null, ''),
        ];

        for (final (name, value, expr) in rejected) {
          expect(
            lookupUnicodeProperty(name, value),
            isNull,
            reason: 'Expected lookupUnicodeProperty($name, $value) to be null',
          );
          expect(
            () => RegExp('\\p{$expr}', unicode: true),
            throwsFormatException,
            reason: 'Expected Dart 3.14 RegExp to reject \\p{$expr}',
          );
        }
      },
    );
  });

  group('Case-folding exhaustive parity (/iu 1.1M & legacy /i 65K)', () {
    test(
      'foldCodePointsUnicode achieves 100.000% parity across all 1,114,112 CPs',
      () async {
        // 1. Discover ALL code points with any fold partner in Dart 3.14 /iu.
        final dartParticipants = await _discoverAllUnicodeFoldParticipants();

        // 2. Collect ALL code points with any fold partner in foldCodePointsUnicode.
        final tableClasses = <int, Set<int>>{};
        for (final cp in dartParticipants) {
          final folded = foldCodePointsUnicode(<CodePointRange>[
            CodePointRange.single(cp),
          ]);
          final set = <int>{
            for (final r in folded)
              for (var x = r.start; x < r.end; x++) x,
          };
          if (set.length > 1) {
            tableClasses[cp] = set;
          }
        }

        // Prove via 21-bit bit-slice partitioning that foldCodePointsUnicode
        // invents zero fold partners for any singleton in [0, 0x110000)
        // (neither internal singleton-to-singleton pairs nor cross-folds into
        // dartParticipants).
        final participantRanges = normalizeRanges([
          for (final cp in dartParticipants) CodePointRange.single(cp),
        ]);
        final singletonRanges = complementRanges(participantRanges);
        _expectNoInternalFolds(
          singletonRanges,
          foldCodePointsUnicode,
          'foldCodePointsUnicode',
        );
        expect(
          tableClasses.keys.toSet(),
          equals(dartParticipants),
          reason: 'Exact participant set mismatch (expected 2,994 code points)',
        );
        expect(dartParticipants.length, 2994);

        // 3. Verify exact equivalence class of EVERY SINGLE one of the 2,994
        //    participants against live Dart 3.14 RegExp on packed participant string.
        final sortedParticipants = dartParticipants.toList()..sort();
        final packedBuf = StringBuffer();
        for (final cp in sortedParticipants) {
          packedBuf.writeCharCode(cp);
        }
        final packed = packedBuf.toString();
        for (final cp in sortedParticipants) {
          final re = RegExp(
            _escapeRegexChar(cp, unicode: true),
            unicode: true,
            caseSensitive: false,
          );
          final actual = <int>{
            for (final m in re.allMatches(packed))
              packed.substring(m.start, m.end).runes.single,
          };
          expect(
            tableClasses[cp],
            equals(actual),
            reason: 'Unicode /iu fold mismatch for U+${cp.toRadixString(16)}',
          );
        }
      },
    );

    test(
      'foldCodePointsLegacy achieves 100.000% parity across all 65,536 BMP CUs',
      () {
        // 1. Discover ALL BMP code units with any fold partner in Dart 3.14 /i.
        final dartParticipants = _discoverAllLegacyFoldParticipants();
        expect(dartParticipants.length, 2313);

        // 2. Prove via 21-bit bit-slice partitioning across the FULL Unicode
        //    range [0, 0x110000) that foldCodePointsLegacy invents zero fold
        //    partners for any non-participant (neither internal BMP/astral
        //    singleton pairs nor cross-folds into dartParticipants).
        final participantRanges = normalizeRanges([
          for (final cu in dartParticipants) CodePointRange.single(cu),
        ]);
        final singletonRanges = complementRanges(participantRanges);
        _expectNoInternalFolds(
          singletonRanges,
          foldCodePointsLegacy,
          'foldCodePointsLegacy',
        );

        // 3. Verify exact equivalence class of EVERY SINGLE one of the 2,313
        //    participants against live Dart 3.14 RegExp.
        final sortedParticipants = dartParticipants.toList()..sort();
        final packed = String.fromCharCodes(sortedParticipants);
        for (final cu in sortedParticipants) {
          final folded = foldCodePointsLegacy(<CodePointRange>[
            CodePointRange.single(cu),
          ]);
          final expected = <int>{
            for (final r in folded)
              for (var x = r.start; x < r.end; x++) x,
          };
          final re = RegExp(
            _escapeRegexChar(cu, unicode: false),
            unicode: false,
            caseSensitive: false,
          );
          final actual = <int>{
            for (final m in re.allMatches(packed)) packed.codeUnitAt(m.start),
          };
          expect(
            expected,
            equals(actual),
            reason: 'Legacy /i fold mismatch for U+${cu.toRadixString(16)}',
          );
        }

        // 4. Explicit check for all 27 Greek SpecialCasing.txt pairs:
        //    MUST fold in /iu, MUST NOT fold in legacy /i!
        const specialCasingGreekPairs = <(int, int)>[
          (0x1F80, 0x1F88),
          (0x1F81, 0x1F89),
          (0x1F82, 0x1F8A),
          (0x1F83, 0x1F8B),
          (0x1F84, 0x1F8C),
          (0x1F85, 0x1F8D),
          (0x1F86, 0x1F8E),
          (0x1F87, 0x1F8F),
          (0x1F90, 0x1F98),
          (0x1F91, 0x1F99),
          (0x1F92, 0x1F9A),
          (0x1F93, 0x1F9B),
          (0x1F94, 0x1F9C),
          (0x1F95, 0x1F9D),
          (0x1F96, 0x1F9E),
          (0x1F97, 0x1F9F),
          (0x1FA0, 0x1FA8),
          (0x1FA1, 0x1FA9),
          (0x1FA2, 0x1FAA),
          (0x1FA3, 0x1FAB),
          (0x1FA4, 0x1FAC),
          (0x1FA5, 0x1FAD),
          (0x1FA6, 0x1FAE),
          (0x1FA7, 0x1FAF),
          (0x1FB3, 0x1FBC),
          (0x1FC3, 0x1FCC),
          (0x1FF3, 0x1FFC),
        ];
        for (final (lo, hi) in specialCasingGreekPairs) {
          expect(
            foldCodePointsLegacy(<CodePointRange>[CodePointRange.single(lo)]),
            equals(<CodePointRange>[CodePointRange.single(lo)]),
          );
          expect(
            foldCodePointsLegacy(<CodePointRange>[CodePointRange.single(hi)]),
            equals(<CodePointRange>[CodePointRange.single(hi)]),
          );
          final uFold = foldCodePointsUnicode(<CodePointRange>[
            CodePointRange.single(lo),
          ]);
          expect(rangesContain(uFold, lo), isTrue);
          expect(rangesContain(uFold, hi), isTrue);
        }
      },
    );

    test(
      'foldCodePoints* edge cases: empty, unsorted, large sets, astral in legacy, spotlight classes',
      () {
        // Empty inputs.
        expect(foldCodePointsUnicode(const <CodePointRange>[]), isEmpty);
        expect(foldCodePointsLegacy(const <CodePointRange>[]), isEmpty);

        // Unsorted & overlapping inputs return fresh normalized lists.
        final input = <CodePointRange>[
          const CodePointRange(0x63, 0x65), // c..d
          const CodePointRange(0x61, 0x64), // a..c
        ];
        final folded = foldCodePointsUnicode(input);
        expect(
          folded,
          equals(const <CodePointRange>[
            CodePointRange(0x41, 0x45), // A..D
            CodePointRange(0x61, 0x65), // a..d
          ]),
        );
        // Mutating returned list must not affect future calls.
        folded.clear();
        expect(foldCodePointsUnicode(input), hasLength(2));

        // Astral ranges passed to foldCodePointsLegacy are preserved unchanged.
        final mixed = <CodePointRange>[
          const CodePointRange.single(0x61), // 'a'
          const CodePointRange(0x10400, 0x10402), // Deseret capital
        ];
        expect(
          foldCodePointsLegacy(mixed),
          equals(const <CodePointRange>[
            CodePointRange.single(0x41),
            CodePointRange.single(0x61),
            CodePointRange(0x10400, 0x10402),
          ]),
        );

        // Unicode /iu folds astral Deseret & Unicode 17.0 Beria Erfe.
        final beria = foldCodePointsUnicode(const <CodePointRange>[
          CodePointRange.single(0x16EA0),
        ]);
        expect(
          beria,
          equals(const <CodePointRange>[
            CodePointRange.single(0x16EA0),
            CodePointRange.single(0x16EBB),
          ]),
        );

        // Large-set two-pointer sweep path (> 64 code points): \P{Lowercase}.
        final nonLower = complementRanges(lookupUnicodeProperty('Lowercase')!);
        final foldedNonLower = foldCodePointsUnicode(nonLower);
        // Must include both 'a' and 'A' (since 'A' is in \P{Lowercase} and folds to 'a').
        expect(rangesContain(foldedNonLower, 0x61), isTrue);
        expect(rangesContain(foldedNonLower, 0x41), isTrue);
        expect(
          rangesContain(foldedNonLower, 0x017F),
          isTrue,
        ); // 'S' folds to 'ſ'

        // Turkish dotless i / dotted I (status T excluded in both modes).
        expect(
          foldCodePointsUnicode(const <CodePointRange>[
            CodePointRange.single(0x0130),
          ]),
          equals(const <CodePointRange>[CodePointRange.single(0x0130)]),
        );
        expect(
          foldCodePointsUnicode(const <CodePointRange>[
            CodePointRange.single(0x0131),
          ]),
          equals(const <CodePointRange>[CodePointRange.single(0x0131)]),
        );

        // Kelvin sign U+212A & long s U+017F: fold in /iu, singletons in legacy /i.
        expect(
          foldCodePointsUnicode(const <CodePointRange>[
            CodePointRange.single(0x212A),
          ]),
          equals(const <CodePointRange>[
            CodePointRange.single(0x4B),
            CodePointRange.single(0x6B),
            CodePointRange.single(0x212A),
          ]),
        );
        expect(
          foldCodePointsLegacy(const <CodePointRange>[
            CodePointRange.single(0x212A),
          ]),
          equals(const <CodePointRange>[CodePointRange.single(0x212A)]),
        );
        expect(
          foldCodePointsLegacy(const <CodePointRange>[
            CodePointRange.single(0x017F),
          ]),
          equals(const <CodePointRange>[CodePointRange.single(0x017F)]),
        );
      },
    );
  });

  group('tool/generate_unicode_tables.dart CLI verification', () {
    test(
      '--check exits 0 on up-to-date tables and non-zero on modified copy',
      () async {
        final dartExe = Platform.resolvedExecutable;
        final pkgUri = await Isolate.resolvePackageUri(
          Uri.parse('package:re2dart/re2dart.dart'),
        );
        expect(
          pkgUri,
          isNotNull,
          reason: 'Unable to resolve package:re2dart root URI',
        );
        final pkgDir = p.dirname(p.dirname(pkgUri!.toFilePath()));

        final tempDir = Directory.systemTemp.createTempSync(
          're2dart_ucd_test_',
        );
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final sourceFile = File(
          p.join(
            pkgDir,
            'lib',
            'src',
            'third_party',
            'unicode',
            'unicode_tables.g.dart',
          ),
        );
        final sourceText = sourceFile.readAsStringSync();
        final tempCopy = File(p.join(tempDir.path, 'unicode_tables.g.dart'))
          ..writeAsStringSync(sourceText);
        final tempModified = File(
          p.join(tempDir.path, 'unicode_tables_modified.g.dart'),
        )..writeAsStringSync('$sourceText\n// modified\n');
        final emptyUcd = Directory(p.join(tempDir.path, 'empty_ucd'))
          ..createSync();

        // The default --check downloads the UCD files into the cache that the
        // --offline invocations below read, so it has to finish first.
        final okResult = await Process.run(
          dartExe,
          <String>['run', 'tool/generate_unicode_tables.dart', '--check'],
          workingDirectory: pkgDir,
        );
        expect(
          okResult.exitCode,
          0,
          reason: 'stdout: ${okResult.stdout}\nstderr: ${okResult.stderr}',
        );

        final results = await Future.wait<ProcessResult>(<
          Future<ProcessResult>
        >[
          // 1. Identical copy with --check --offline --output=<temp> exits 0.
          Process.run(
            dartExe,
            <String>[
              'run',
              'tool/generate_unicode_tables.dart',
              '--check',
              '--offline',
              '--output=${tempCopy.path}',
            ],
            workingDirectory: pkgDir,
          ),
          // 2. Modified copy with --check --offline --output=<temp> exits != 0.
          Process.run(
            dartExe,
            <String>[
              'run',
              'tool/generate_unicode_tables.dart',
              '--check',
              '--offline',
              '--output=${tempModified.path}',
            ],
            workingDirectory: pkgDir,
          ),
          // 3. --offline against empty --ucd-dir fails cleanly.
          Process.run(
            dartExe,
            <String>[
              'run',
              'tool/generate_unicode_tables.dart',
              '--check',
              '--offline',
              '--ucd-dir=${emptyUcd.path}',
            ],
            workingDirectory: pkgDir,
          ),
        ]);

        final copyOk = results[0];
        final copyModified = results[1];
        final offlineMissing = results[2];

        expect(
          copyOk.exitCode,
          0,
          reason: 'stdout: ${copyOk.stdout}\nstderr: ${copyOk.stderr}',
        );
        expect(copyModified.exitCode, isNot(0));
        expect(copyModified.stderr.toString(), contains('out of date'));
        expect(offlineMissing.exitCode, isNot(0));
        expect(offlineMissing.stderr.toString(), contains('missing'));
      },
    );
  });
}
