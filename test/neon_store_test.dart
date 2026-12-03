import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notably/core/sync/neon_store.dart';

/// Pure-Dart tests for the bits of [NeonStore] that lose user data silently
/// when they are wrong.
///
/// The bytea codec earns its own suite: a bad encode does not throw, it stores
/// the digits of a JSON array instead of the ink, and every drawing then
/// decodes to zero strokes on the next device. That shipped once already. The
/// live Data API round trip still has to be checked against a real Neon branch
/// (docs/neon-migration.md, Phase 0 step 6) — this locks down our half of it.
void main() {
  group('encodeBytea', () {
    test('renders a Postgres hex literal', () {
      final bytes = Uint8List.fromList([0x00, 0x0f, 0x10, 0xff, 0xa5]);
      expect(NeonStore.encodeBytea(bytes), r'\x000f10ffa5');
    });

    test('is lowercase and zero-padded for every byte value', () {
      final all = Uint8List.fromList(List<int>.generate(256, (i) => i));
      final hex = NeonStore.encodeBytea(all);
      expect(hex.startsWith(r'\x'), isTrue);
      // Two characters per byte, no shortcuts for values below 0x10.
      expect(hex.length, 2 + 256 * 2);
      expect(hex.substring(2), hex.substring(2).toLowerCase());
      expect(hex.substring(2, 6), '0001');
    });

    test('encodes empty input as the empty bytea', () {
      expect(NeonStore.encodeBytea(Uint8List(0)), NeonStore.kEmptyBytea);
    });

    test('round-trips an ink-sized payload byte for byte', () {
      // Packed Float32 triples (x, y, pressure), as strokes are stored.
      final page = Uint8List(3 * 4 * 2000);
      for (var i = 0; i < page.length; i++) {
        page[i] = (i * 31 + 7) & 0xff;
      }
      final decoded = NeonStore.decodeByteaForTest(
        NeonStore.encodeBytea(page),
      );
      expect(decoded, isNotNull);
      expect(decoded, equals(page));
    });
  });

  group('decodeBytea', () {
    test('reads hex returned by PostgREST', () {
      expect(
        NeonStore.decodeByteaForTest(r'\x00ff10'),
        equals(Uint8List.fromList([0x00, 0xff, 0x10])),
      );
    });

    test('reads base64, which a JSON-typed path produces instead', () {
      final bytes = Uint8List.fromList([1, 2, 3, 250]);
      expect(
        NeonStore.decodeByteaForTest(base64Encode(bytes)),
        equals(bytes),
      );
    });

    test('passes through raw byte lists', () {
      expect(
        NeonStore.decodeByteaForTest(<int>[4, 5, 6]),
        equals(Uint8List.fromList([4, 5, 6])),
      );
    });

    test('decodes the empty bytea to no bytes rather than null', () {
      expect(NeonStore.decodeByteaForTest(r'\x'), equals(Uint8List(0)));
    });

    test('returns null for a missing column', () {
      expect(NeonStore.decodeByteaForTest(null), isNull);
    });

    test('returns null for truncated hex instead of guessing', () {
      // An odd nibble count means the payload was cut. Dropping the last byte
      // would hand SyncEngine a stroke list that parses but is wrong.
      expect(NeonStore.decodeByteaForTest(r'\x00ff1'), isNull);
    });

    test('returns null for non-hex characters after the prefix', () {
      expect(NeonStore.decodeByteaForTest(r'\x00zz'), isNull);
    });

    test('returns null for a string that is neither hex nor base64', () {
      expect(NeonStore.decodeByteaForTest('not bytes at all!!'), isNull);
    });
  });

  group('construction', () {
    test('refuses to build without a Data API URL', () {
      expect(
        () => NeonStore(
          uid: 'user_123',
          accessToken: () async => 'token',
          dataApiUrl: '',
        ),
        throwsArgumentError,
      );
    });

    test('refuses a URL that is only whitespace or slashes', () {
      expect(
        () => NeonStore(
          uid: 'user_123',
          accessToken: () async => 'token',
          dataApiUrl: '  /  ',
        ),
        throwsArgumentError,
      );
    });
  });
}
