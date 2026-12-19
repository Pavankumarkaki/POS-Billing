/// A Bluetooth Classic (SPP) thermal printer.
///
/// **This file is not verified.** There is no Bluetooth adapter and no printer
/// on the machine it was written on, so what is proven is that it compiles,
/// honours the [Printer] interface, and sends the same bytes the LAN printer
/// sends (which ARE verified, against a real socket). Whether paper comes out
/// of your printer is untested. See HARDWARE_TEST.md.
///
/// Three things this has to get right, each of which is a common failure at a
/// counter:
///
///   1. **Permission.** Android 12 and later require BLUETOOTH_CONNECT at
///      runtime. Without it the paired-device list comes back empty and the
///      app looks broken rather than unpermitted.
///   2. **Paired devices only.** The brief says list only paired printers.
///      Discovery would show every phone and earbud in the restaurant, and the
///      owner would have to know a MAC address to pick the right one.
///   3. **A fresh, paced connection for each job.** SPP connections drop when
///      the printer sleeps, and a quick liveness check can pass on a dead
///      link. Small printers also drop the link if a receipt arrives faster
///      than they print it. So every job connects, sends in small chunks with
///      a pause between them, and disconnects. See [SppLink].
///
/// print_bluetooth_thermal is still used for permission, the on/off check and
/// the paired list. It is not used to send jobs: see [MethodChannelSppLink].
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:print_bluetooth_thermal/print_bluetooth_thermal.dart';

import 'esc_pos.dart';
import 'printer.dart';

/// A printer the owner can choose in settings.
class PairedPrinter {
  const PairedPrinter({required this.name, required this.address});
  final String name;
  final String address;
}

/// What one attempt to send a job over SPP came back with.
class SppOutcome {
  const SppOutcome({required this.ok, required this.stage, this.detail = ''});

  final bool ok;

  /// `connect` if the link never came up, `write` if it broke mid-job,
  /// `done` on success.
  final String stage;
  final String detail;

  static SppOutcome fromMap(Object? raw) {
    final map = (raw as Map?) ?? const {};
    return SppOutcome(
      ok: map['ok'] == true,
      stage: (map['stage'] as String?) ?? 'write',
      detail: (map['detail'] as String?) ?? '',
    );
  }
}

/// Sends one complete job to a printer. Injected so tests need no hardware.
abstract class SppLink {
  Future<SppOutcome> send(
    String address,
    Uint8List bytes, {
    required int chunkSize,
    required Duration chunkDelay,
  });

  /// Gives up on a job in flight. Safe to call when nothing is running.
  Future<void> abort();
}

/// The app's own native sender (`SppPrintChannel.kt`).
///
/// Not print_bluetooth_thermal's writeBytes: that plugin puts a `\n` in front
/// of every write, so a job cannot be paced across several writes through it,
/// and sending a whole receipt in one burst overflows small printers. See the
/// Kotlin file for the full story.
class MethodChannelSppLink implements SppLink {
  const MethodChannelSppLink();

  static const _channel = MethodChannel('lekka/bt_spp');

  @override
  Future<SppOutcome> send(
    String address,
    Uint8List bytes, {
    required int chunkSize,
    required Duration chunkDelay,
  }) async {
    final raw = await _channel.invokeMethod<Object?>('print', {
      'address': address,
      'bytes': bytes,
      'chunkSize': chunkSize,
      'chunkDelayMs': chunkDelay.inMilliseconds,
    });
    return SppOutcome.fromMap(raw);
  }

  @override
  Future<void> abort() async {
    try {
      await _channel.invokeMethod<Object?>('abort');
    } on Object {
      // Nothing to abort, or the channel is gone: either way it has stopped.
    }
  }
}

class BluetoothPrinter implements Printer {
  BluetoothPrinter({
    this.link = const MethodChannelSppLink(),
    this.connectTimeout = const Duration(seconds: 30),
    this.chunkSize = 512,
    this.chunkDelay = const Duration(milliseconds: 30),
    Future<bool> Function()? hasPermission,
    Future<bool> Function()? bluetoothOn,
  })  : _hasPermission = hasPermission ?? ensurePermission,
        _bluetoothOn = bluetoothOn ?? isBluetoothOn;

  final SppLink link;
  final Future<bool> Function() _hasPermission;
  final Future<bool> Function() _bluetoothOn;

  /// Time allowed to open the connection, on top of the time the data takes.
  /// Each job opens a fresh connection, and SPP can take several seconds,
  /// including one retry with the insecure socket some printers need; each
  /// attempt can take about 12 seconds to fail.
  final Duration connectTimeout;

  /// Bytes per write, and the pause between writes.
  ///
  /// 512 bytes every 30 ms is about 15 KB/s, below what a 58 mm head prints
  /// (roughly 20-30 KB/s of raster), so the printer's buffer never fills.
  /// Sending faster is what made small printers drop the link mid-receipt.
  final int chunkSize;
  final Duration chunkDelay;

  @override
  PrinterKind get kind => PrinterKind.bluetooth;

  /// Always false: each job opens and closes its own connection.
  @override
  bool get isConnected => false;

  /// How long a job of [length] bytes is allowed to take, end to end.
  ///
  /// Assumes each write itself can take as long as the pause, then doubles it
  /// for slow phones, plus the connect allowance and a fixed margin.
  Duration timeoutFor(int length) {
    final chunks = (length / chunkSize).ceil();
    final sending = chunkDelay * (chunks * 4);
    return connectTimeout + sending + const Duration(seconds: 10);
  }

  /// Asks for BLUETOOTH_CONNECT if it has not been granted.
  ///
  /// Returns whether printing can go ahead. Called before listing devices and
  /// before each job, because the owner can revoke it in Settings at any time.
  static Future<bool> ensurePermission() async {
    if (await PrintBluetoothThermal.isPermissionBluetoothGranted) {
      return true;
    }
    final status = await Permission.bluetoothConnect.request();
    return status.isGranted;
  }

  /// Whether Bluetooth itself is switched on.
  static Future<bool> isBluetoothOn() =>
      PrintBluetoothThermal.bluetoothEnabled;

  /// Printers the phone is already paired with.
  ///
  /// Only paired devices, as the brief requires. Pairing happens in Android's
  /// own Bluetooth settings, which handles the PIN properly; duplicating that
  /// here would be worse and less familiar.
  static Future<List<PairedPrinter>> pairedPrinters() async {
    if (!await ensurePermission()) return const [];
    try {
      final devices = await PrintBluetoothThermal.pairedBluetooths;
      return [
        for (final d in devices)
          PairedPrinter(name: d.name, address: d.macAdress),
      ];
    } on Object {
      // A platform exception here is almost always Bluetooth being off, which
      // the settings screen checks for separately and reports better.
      return const [];
    }
  }

  @override
  Future<PrintResult> printBitmap(
    MonoBitmap bitmap, {
    required PrinterConfig config,
    String? jobName,
  }) async {
    if (config.address.trim().isEmpty) {
      return const PrintResult.failure(
        'No printer chosen. Pick one in Settings.',
      );
    }

    try {
      if (!await _hasPermission()) {
        return const PrintResult.failure(
          'This app needs Bluetooth permission to print. '
          'Allow it in Settings.',
        );
      }

      if (!await _bluetoothOn()) {
        return const PrintResult.failure(
          'Bluetooth is switched off. Turn it on and try again.',
        );
      }

      final bytes = EscPos.job(bitmap, config);
      final outcome = await link
          .send(
            config.address.trim(),
            bytes,
            chunkSize: chunkSize,
            chunkDelay: chunkDelay,
          )
          .timeout(timeoutFor(bytes.length));

      if (outcome.ok) return const PrintResult.success();

      if (outcome.stage == 'connect') {
        return PrintResult.failure(
          'Could not connect to the printer. Check it is switched on and '
          'in range.',
          detail: 'connect to ${config.address}: ${outcome.detail}',
        );
      }

      return PrintResult.failure(
        'The printer stopped responding part way through. Try again.',
        detail: outcome.detail,
      );
    } on TimeoutException catch (e) {
      await link.abort();
      return PrintResult.failure(
        'The printer did not finish the receipt. Check for a paper jam.',
        detail: '$e',
      );
    } on Object catch (e) {
      await link.abort();
      return PrintResult.failure(
        'Could not print over Bluetooth.',
        detail: '$e',
      );
    }
  }

  @override
  Future<void> disconnect() async {
    await link.abort();
  }
}
