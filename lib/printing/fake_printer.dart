/// A printer that writes files instead of burning paper.
///
/// Required by the definition of done: the fake printer writes the receipt
/// bitmap to a file you can open and look at. It is also how the billing flow
/// is tested end to end without hardware, and how a receipt can be checked
/// before the real printer arrives.
///
/// Writes two files per job:
///   `receipt-A_2627_000123.png`  the bitmap, as you would see it on paper
///   `receipt-A_2627_000123.bin`  the exact bytes a real printer would receive
///
/// The `.bin` matters more than it looks. When a real printer misbehaves, the
/// question is always whether the app sent the wrong bytes or the printer
/// mishandled the right ones, and this answers it.
///
/// Both land in [FakePrinter.directory], which is private to the app. When a
/// [ReceiptGallery] is given (always, in the app) the `.png` is also copied
/// to Pictures/Lekka, where Gallery and file managers can see it. The `.bin`
/// stays private: it means nothing to an owner.
library;

import 'dart:io';
import 'dart:typed_data';

import 'esc_pos.dart';
import 'png.dart';
import 'printer.dart';
import 'receipt_gallery.dart';

class FakePrinter implements Printer {
  FakePrinter({
    required this.directory,
    this.gallery,
    this.failNext = false,
  });

  /// Where the files go. The app points this at its documents directory;
  /// tests point it at a temporary one.
  final Directory directory;

  /// Where the owner sees the image. Null in tests, which have no phone.
  final ReceiptGallery? gallery;

  /// Makes the next job fail, so the failure path can be exercised without
  /// unplugging anything. The brief requires a printer failure never to lose a
  /// bill, and that is hard to test with a printer that always works.
  bool failNext;

  @override
  PrinterKind get kind => PrinterKind.fake;

  bool _connected = false;

  @override
  bool get isConnected => _connected;

  /// Every job written so far, newest last. Tests assert on this.
  final List<String> written = [];

  @override
  Future<PrintResult> printBitmap(
    MonoBitmap bitmap, {
    required PrinterConfig config,
    String? jobName,
  }) async {
    if (failNext) {
      failNext = false;
      _connected = false;
      return const PrintResult.failure(
        'The printer did not respond.',
        detail: 'FakePrinter.failNext was set',
      );
    }

    try {
      if (!directory.existsSync()) {
        directory.createSync(recursive: true);
      }

      // Slashes in an invoice number are not valid in a file name.
      final safe = (jobName ?? 'receipt').replaceAll(RegExp(r'[^\w.-]'), '_');

      final pngBytes = encodeMonoPng(bitmap);
      final png = File('${directory.path}/receipt-$safe.png');
      await png.writeAsBytes(pngBytes, flush: true);

      final bin = File('${directory.path}/receipt-$safe.bin');
      await bin.writeAsBytes(
        Uint8List.fromList(EscPos.job(bitmap, config)),
        flush: true,
      );

      written.add(png.path);

      final shared = gallery;
      if (shared != null) {
        final saved = await shared.savePng(
          'receipt-$safe.png',
          pngBytes,
        );
        if (!saved.ok) {
          // Reported as a failure: a receipt the owner cannot find is the
          // exact problem this copy exists to fix, and the bill itself is
          // already saved either way.
          return PrintResult.failure(
            saved.error == 'permission'
                ? 'Allow storage access so receipts can be saved to '
                    'Pictures, then try again.'
                : 'Could not save the receipt to Pictures.',
            detail: saved.error,
          );
        }
        _connected = true;
        return PrintResult.success(artefactPath: saved.location);
      }

      _connected = true;
      return PrintResult.success(artefactPath: png.path);
    } on Object catch (e) {
      return PrintResult.failure(
        'Could not write the receipt file.',
        detail: '$e',
      );
    }
  }

  @override
  Future<void> disconnect() async => _connected = false;
}
