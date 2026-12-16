// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'calc_scanner.dart';

// **************************************************************************
// Re2dartGenerator
// **************************************************************************

final class _$CalcScanner extends CalcScanner {
  _$CalcScanner(super.source, {super.sourceUrl}) : super._();

  @override
  Token? scan() {
    final end = source.length;
    while (position < end) {
      final start = position;
      var pos = start;
      var matchedRule = -1;
      var marker = -1;
      var r0 = -1;
      var r1 = -1;
      var r2 = -1;
      var r3 = -1;
      var state = 0;
      scanLoop:
      while (true) {
        switch (state) {
          case 0:
            if (pos >= end) {
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case >= 0x09 && <= 0x0D ||
                  0x20 ||
                  0xA0 ||
                  0x1680 ||
                  >= 0x2000 && <= 0x200A ||
                  >= 0x2028 && <= 0x2029 ||
                  0x202F ||
                  0x205F ||
                  0x3000 ||
                  0xFEFF:
                pos++;
                state = 1;
              case >= 0x28 && <= 0x29 || 0x2B || 0x2D:
                pos++;
                matchedRule = 8;
                marker = pos;
                break scanLoop;
              case 0x2A:
                pos++;
                if (pos >= end) {
                  matchedRule = 8;
                  marker = pos;
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case 0x2A:
                    pos++;
                    matchedRule = 2;
                    marker = pos;
                    break scanLoop;
                  default:
                    matchedRule = 8;
                    marker = pos;
                    break scanLoop;
                }
              case 0x2F:
                pos++;
                if (pos >= end) {
                  matchedRule = 8;
                  marker = pos;
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case 0x2F:
                    pos++;
                    state = 12;
                  default:
                    matchedRule = 8;
                    marker = pos;
                    break scanLoop;
                }
              case 0x30:
                r0 = pos;
                r1 = pos;
                r2 = pos;
                pos++;
                r3 = pos;
                matchedRule = 6;
                marker = pos;
                if (pos >= end) {
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case 0x2E:
                    pos++;
                    state = 13;
                  case >= 0x30 && <= 0x39:
                    pos++;
                    state = 6;
                  case 0x58 || 0x78:
                    pos++;
                    if (pos >= end) {
                      break scanLoop;
                    }
                    final c2 = source.codeUnitAt(pos);
                    switch (c2) {
                      case >= 0x30 && <= 0x39 ||
                          >= 0x41 && <= 0x46 ||
                          >= 0x61 && <= 0x66:
                        pos++;
                        while (pos < end) {
                          final kc3 = source.codeUnitAt(pos);
                          if (!((kc3 >= 0x30 && kc3 <= 0x39) ||
                              (kc3 >= 0x41 && kc3 <= 0x46) ||
                              (kc3 >= 0x61 && kc3 <= 0x66))) {
                            break;
                          }
                          pos++;
                        }
                        r0 = pos;
                        matchedRule = 5;
                        marker = pos;
                        break scanLoop;
                      default:
                        break scanLoop;
                    }
                  default:
                    break scanLoop;
                }
              case >= 0x31 && <= 0x39:
                r0 = pos;
                r2 = pos;
                pos++;
                state = 6;
              case 0x3D:
                pos++;
                if (pos >= end) {
                  matchedRule = 8;
                  marker = pos;
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case 0x3D:
                    pos++;
                    matchedRule = 3;
                    marker = pos;
                    break scanLoop;
                  default:
                    matchedRule = 8;
                    marker = pos;
                    break scanLoop;
                }
              case >= 0x41 && <= 0x5A ||
                  0x5F ||
                  >= 0x61 && <= 0x6B ||
                  >= 0x6D && <= 0x71 ||
                  >= 0x73 && <= 0x7A:
                r0 = pos;
                pos++;
                state = 8;
              case 0x6C:
                r0 = pos;
                pos++;
                if (pos >= end) {
                  r1 = pos;
                  matchedRule = 7;
                  marker = pos;
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case >= 0x30 && <= 0x39 ||
                      >= 0x41 && <= 0x5A ||
                      0x5F ||
                      >= 0x61 && <= 0x64 ||
                      >= 0x66 && <= 0x7A:
                    pos++;
                    state = 8;
                  case 0x65:
                    pos++;
                    if (pos >= end) {
                      r1 = pos;
                      matchedRule = 7;
                      marker = pos;
                      break scanLoop;
                    }
                    final c2 = source.codeUnitAt(pos);
                    switch (c2) {
                      case >= 0x30 && <= 0x39 ||
                          >= 0x41 && <= 0x5A ||
                          0x5F ||
                          >= 0x61 && <= 0x73 ||
                          >= 0x75 && <= 0x7A:
                        pos++;
                        state = 8;
                      case 0x74:
                        pos++;
                        if (pos >= end) {
                          matchedRule = 0;
                          marker = pos;
                          break scanLoop;
                        }
                        final c3 = source.codeUnitAt(pos);
                        switch (c3) {
                          case >= 0x30 && <= 0x39 ||
                              >= 0x41 && <= 0x5A ||
                              0x5F ||
                              >= 0x61 && <= 0x7A:
                            pos++;
                            state = 8;
                          default:
                            matchedRule = 0;
                            marker = pos;
                            break scanLoop;
                        }
                      default:
                        r1 = pos;
                        matchedRule = 7;
                        marker = pos;
                        break scanLoop;
                    }
                  default:
                    r1 = pos;
                    matchedRule = 7;
                    marker = pos;
                    break scanLoop;
                }
              case 0x72:
                r0 = pos;
                pos++;
                if (pos >= end) {
                  r1 = pos;
                  matchedRule = 7;
                  marker = pos;
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case >= 0x30 && <= 0x39 ||
                      >= 0x41 && <= 0x5A ||
                      0x5F ||
                      >= 0x61 && <= 0x64 ||
                      >= 0x66 && <= 0x7A:
                    pos++;
                    state = 8;
                  case 0x65:
                    pos++;
                    if (pos >= end) {
                      r1 = pos;
                      matchedRule = 7;
                      marker = pos;
                      break scanLoop;
                    }
                    final c2 = source.codeUnitAt(pos);
                    switch (c2) {
                      case >= 0x30 && <= 0x39 ||
                          >= 0x41 && <= 0x5A ||
                          0x5F ||
                          >= 0x61 && <= 0x73 ||
                          >= 0x75 && <= 0x7A:
                        pos++;
                        state = 8;
                      case 0x74:
                        pos++;
                        if (pos >= end) {
                          r1 = pos;
                          matchedRule = 7;
                          marker = pos;
                          break scanLoop;
                        }
                        final c3 = source.codeUnitAt(pos);
                        switch (c3) {
                          case >= 0x30 && <= 0x39 ||
                              >= 0x41 && <= 0x5A ||
                              0x5F ||
                              >= 0x61 && <= 0x74 ||
                              >= 0x76 && <= 0x7A:
                            pos++;
                            state = 8;
                          case 0x75:
                            pos++;
                            if (pos >= end) {
                              r1 = pos;
                              matchedRule = 7;
                              marker = pos;
                              break scanLoop;
                            }
                            final c4 = source.codeUnitAt(pos);
                            switch (c4) {
                              case >= 0x30 && <= 0x39 ||
                                  >= 0x41 && <= 0x5A ||
                                  0x5F ||
                                  >= 0x61 && <= 0x71 ||
                                  >= 0x73 && <= 0x7A:
                                pos++;
                                state = 8;
                              case 0x72:
                                pos++;
                                if (pos >= end) {
                                  r1 = pos;
                                  matchedRule = 7;
                                  marker = pos;
                                  break scanLoop;
                                }
                                final c5 = source.codeUnitAt(pos);
                                switch (c5) {
                                  case >= 0x30 && <= 0x39 ||
                                      >= 0x41 && <= 0x5A ||
                                      0x5F ||
                                      >= 0x61 && <= 0x6D ||
                                      >= 0x6F && <= 0x7A:
                                    pos++;
                                    state = 8;
                                  case 0x6E:
                                    pos++;
                                    if (pos >= end) {
                                      matchedRule = 1;
                                      marker = pos;
                                      break scanLoop;
                                    }
                                    final c6 = source.codeUnitAt(pos);
                                    switch (c6) {
                                      case >= 0x30 && <= 0x39 ||
                                          >= 0x41 && <= 0x5A ||
                                          0x5F ||
                                          >= 0x61 && <= 0x7A:
                                        pos++;
                                        state = 8;
                                      default:
                                        matchedRule = 1;
                                        marker = pos;
                                        break scanLoop;
                                    }
                                  default:
                                    r1 = pos;
                                    matchedRule = 7;
                                    marker = pos;
                                    break scanLoop;
                                }
                              default:
                                r1 = pos;
                                matchedRule = 7;
                                marker = pos;
                                break scanLoop;
                            }
                          default:
                            r1 = pos;
                            matchedRule = 7;
                            marker = pos;
                            break scanLoop;
                        }
                      default:
                        r1 = pos;
                        matchedRule = 7;
                        marker = pos;
                        break scanLoop;
                    }
                  default:
                    r1 = pos;
                    matchedRule = 7;
                    marker = pos;
                    break scanLoop;
                }
              default:
                break scanLoop;
            }
          case 1:
            if (pos >= end) {
              matchedRule = 9;
              marker = pos;
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case >= 0x09 && <= 0x0D ||
                  0x20 ||
                  0xA0 ||
                  0x1680 ||
                  >= 0x2000 && <= 0x200A ||
                  >= 0x2028 && <= 0x2029 ||
                  0x202F ||
                  0x205F ||
                  0x3000 ||
                  0xFEFF:
                pos++;
                state = 1;
              default:
                matchedRule = 9;
                marker = pos;
                break scanLoop;
            }
          case 6:
            r3 = pos;
            matchedRule = 6;
            marker = pos;
            if (pos >= end) {
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case 0x2E:
                pos++;
                state = 13;
              case >= 0x30 && <= 0x39:
                pos++;
                state = 6;
              default:
                break scanLoop;
            }
          case 8:
            while (pos < end) {
              final kc = source.codeUnitAt(pos);
              if (!((kc >= 0x30 && kc <= 0x39) ||
                  (kc >= 0x41 && kc <= 0x5A) ||
                  kc == 0x5F ||
                  (kc >= 0x61 && kc <= 0x7A))) {
                break;
              }
              pos++;
            }
            r1 = pos;
            matchedRule = 7;
            marker = pos;
            break scanLoop;
          case 12:
            while (pos < end) {
              final kc = source.codeUnitAt(pos);
              if (kc == 0x0A || kc == 0x0D || (kc >= 0xD800 && kc <= 0xDBFF)) {
                break;
              }
              pos++;
            }
            if (pos >= end) {
              matchedRule = 9;
              marker = pos;
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case >= 0xD800 && <= 0xDBFF:
                pos++;
                state = 18;
              default:
                matchedRule = 9;
                marker = pos;
                break scanLoop;
            }
          case 13:
            if (pos >= end) {
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case >= 0x30 && <= 0x39:
                pos++;
                state = 19;
              default:
                break scanLoop;
            }
          case 18:
            if (pos >= end) {
              matchedRule = 9;
              marker = pos;
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case 0x0A || 0x0D:
                matchedRule = 9;
                marker = pos;
                break scanLoop;
              case >= 0xD800 && <= 0xDBFF:
                matchedRule = 9;
                marker = pos;
                pos++;
                state = 18;
              case >= 0xDC00 && <= 0xDFFF:
                pos++;
                state = 12;
              default:
                matchedRule = 9;
                marker = pos;
                pos++;
                state = 12;
            }
          case 19:
            r1 = pos;
            matchedRule = 4;
            marker = pos;
            if (pos >= end) {
              break scanLoop;
            }
            final c = source.codeUnitAt(pos);
            switch (c) {
              case >= 0x30 && <= 0x39:
                pos++;
                state = 19;
              case 0x45 || 0x65:
                pos++;
                if (pos >= end) {
                  break scanLoop;
                }
                final c1 = source.codeUnitAt(pos);
                switch (c1) {
                  case 0x2B || 0x2D:
                    pos++;
                    if (pos >= end) {
                      break scanLoop;
                    }
                    final c2 = source.codeUnitAt(pos);
                    switch (c2) {
                      case >= 0x30 && <= 0x39:
                        pos++;
                        state = 26;
                      default:
                        break scanLoop;
                    }
                  case >= 0x30 && <= 0x39:
                    pos++;
                    state = 26;
                  default:
                    break scanLoop;
                }
              default:
                break scanLoop;
            }
          default:
            while (pos < end) {
              final kc = source.codeUnitAt(pos);
              if (kc < 0x30 || kc > 0x39) {
                break;
              }
              pos++;
            }
            r1 = pos;
            matchedRule = 4;
            marker = pos;
            break scanLoop;
        }
      }
      if (matchedRule < 0) {
        final unmatchedEnd =
            start + 1 < end &&
                (source.codeUnitAt(start) & 0xFC00) == 0xD800 &&
                (source.codeUnitAt(start + 1) & 0xFC00) == 0xDC00
            ? start + 2
            : start + 1;
        onUnmatched(file.span(start, unmatchedEnd));
      }
      final endPos = marker;
      position = endPos;
      setMatchRange(start, endPos);
      switch (matchedRule) {
        case 0:
          return super._let();
        case 1:
          return super._return();
        case 2:
          return super._power();
        case 3:
          return super._equals();
        case 4:
          return super._float(double.parse(source.substring(r0, r1)));
        case 5:
          return super._hex(parseIntCapture(source.substring(r1, r0), r1, r0));
        case 6:
          return super._decimal(
            parseIntCapture(source.substring(r2, r3), r2, r3),
          );
        case 7:
          return super._identifier(file.span(r0, r1));
        case 8:
          return super._punct();
        case 9:
          super._trivia();
      }
    }
    return null;
  }
}
