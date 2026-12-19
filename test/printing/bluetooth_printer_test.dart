/// The Bluetooth printer's decisions, with the radio replaced by a fake.
///
/// What this proves: the exact ESC/POS job reaches the sender untouched (no
/// stray leading byte), it is sent with pacing, and each way a send can fail
/// becomes the right message. What it cannot prove: that the native sender in
/// SppPrintChannel.kt gets paper out of a real printer. See HARDWARE_TEST.md.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/printing/bluetooth_printer.dart';
import 'package:restaurant_pos/printing/esc_pos.dart';
import 'package:restaurant_pos/printing/printer.dart';

class FakeSppLink implements SppLink {
  FakeSppLink(this.reply);

  /// What the next send returns. Null means never answer.
  SppOutcome? reply;

  final List<Uint8List> sent = [];
  int? lastChunkSize;
  Duration? lastChunkDelay;
  String? lastAddress;
  int aborts = 0;

  @override
  Future<SppOutcome> send(
    String address,
    Uint8List bytes, {
    required int chunkSize,
    required Duration chunkDelay,
  }) {
    sent.add(bytes);
    lastAddress = address;
    lastChunkSize = chunkSize;
    lastChunkDelay = chunkDelay;
    final r = reply;
    return r == null ? Completer<SppOutcome>().future : Future.value(r);
  }

  @override
  Future<void> abort() async => aborts++;
}

MonoBitmap _bitmap({int width = 384, int height = 200}) {
  final bytesPerRow = (width + 7) ~/ 8;
  final bits = Uint8List(bytesPerRow * height);
  for (var i = 0; i < bits.length; i += 3) {
    bits[i] = 0xAA;
  }
  return MonoBitmap(width: width, height: height, bits: bits);
}

const _config = PrinterConfig(
  kind: PrinterKind.bluetooth,
  address: ' 00:11:22:33:44:55 ',
  widthPx: 384,
);

BluetoothPrinter _printer(
  FakeSppLink link, {
  bool permission = true,
  bool on = true,
  Duration connectTimeout = const Duration(seconds: 30),
}) =>
    BluetoothPrinter(
      link: link,
      connectTimeout: connectTimeout,
      hasPermission: () async => permission,
      bluetoothOn: () async => on,
    );

void main() {
  group('BluetoothPrinter', () {
    test('sends exactly the ESC/POS job, paced, to the trimmed address',
        () async {
      final link = FakeSppLink(const SppOutcome(ok: true, stage: 'done'));
      final bitmap = _bitmap();

      final result = await _printer(link).printBitmap(bitmap, config: _config);

      expect(result.ok, isTrue);
      expect(link.sent, hasLength(1));
      expect(link.sent.single, EscPos.job(bitmap, _config));
      // The job starts with ESC @, not the '\n' the old plugin put in front.
      expect(link.sent.single.take(2), [0x1B, 0x40]);
      expect(link.lastAddress, '00:11:22:33:44:55');
      expect(link.lastChunkSize, 512);
      expect(link.lastChunkDelay, const Duration(milliseconds: 30));
    });

    test('a link that never comes up says so, not "part way through"',
        () async {
      final link = FakeSppLink(const SppOutcome(
        ok: false,
        stage: 'connect',
        detail: 'IOException: read failed',
      ));

      final result =
          await _printer(link).printBitmap(_bitmap(), config: _config);

      expect(result.ok, isFalse);
      expect(result.error, startsWith('Could not connect to the printer'));
      expect(result.detail, contains('read failed'));
    });

    test('a link that breaks mid-job keeps the retry message and the cause',
        () async {
      final link = FakeSppLink(const SppOutcome(
        ok: false,
        stage: 'write',
        detail: 'IOException: Broken pipe',
      ));

      final result =
          await _printer(link).printBitmap(_bitmap(), config: _config);

      expect(result.ok, isFalse);
      expect(result.error, contains('stopped responding part way through'));
      expect(result.detail, contains('Broken pipe'));
    });

    test('a job that never finishes is aborted and reported', () async {
      final link = FakeSppLink(null);
      final printer = _printer(link, connectTimeout: Duration.zero);

      final result = await printer.printBitmap(
        _bitmap(height: 8),
        config: _config,
      );

      expect(result.ok, isFalse);
      expect(result.error, contains('did not finish'));
      expect(link.aborts, 1);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('no permission and Bluetooth off are caught before sending',
        () async {
      final link = FakeSppLink(const SppOutcome(ok: true, stage: 'done'));

      final denied = await _printer(link, permission: false)
          .printBitmap(_bitmap(), config: _config);
      final off =
          await _printer(link, on: false).printBitmap(_bitmap(), config: _config);

      expect(denied.error, contains('permission'));
      expect(off.error, contains('switched off'));
      expect(link.sent, isEmpty);
    });

    test('no printer chosen is caught before anything else', () async {
      final link = FakeSppLink(const SppOutcome(ok: true, stage: 'done'));

      final result = await _printer(link).printBitmap(
        _bitmap(),
        config: _config.copyWith(address: '  '),
      );

      expect(result.error, contains('No printer chosen'));
      expect(link.sent, isEmpty);
    });

    test('allows more time for longer receipts', () {
      final printer = _printer(FakeSppLink(null));

      expect(
        printer.timeoutFor(60000),
        greaterThan(printer.timeoutFor(5000)),
      );
      // A long 58 mm receipt (~60 KB) takes about 4 s to send at the paced
      // rate; the allowance is many times that.
      expect(
        printer.timeoutFor(60000),
        greaterThan(const Duration(seconds: 50)),
      );
    });
  });

  group('SppOutcome.fromMap', () {
    test('reads the native reply', () {
      final o = SppOutcome.fromMap(
        {'ok': true, 'stage': 'done', 'detail': 'sent 10 bytes'},
      );
      expect(o.ok, isTrue);
      expect(o.stage, 'done');
      expect(o.detail, 'sent 10 bytes');
    });

    test('treats a missing or odd reply as a failed write', () {
      final o = SppOutcome.fromMap(null);
      expect(o.ok, isFalse);
      expect(o.stage, 'write');
    });
  });
}
