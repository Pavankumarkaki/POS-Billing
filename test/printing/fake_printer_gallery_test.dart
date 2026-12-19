/// The "Save to a file" printer copying receipts to Pictures/Lekka.
///
/// The real copy is done by ReceiptGalleryChannel.kt and needs a phone. This
/// proves the Dart side: the same PNG goes to the gallery under a stable name,
/// the owner is told where, and a failed copy is reported rather than hidden.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:restaurant_pos/printing/fake_printer.dart';
import 'package:restaurant_pos/printing/printer.dart';
import 'package:restaurant_pos/printing/receipt_gallery.dart';

class FakeGallery implements ReceiptGallery {
  FakeGallery(this.reply);

  GallerySave reply;
  final List<String> names = [];
  final List<Uint8List> images = [];

  @override
  Future<GallerySave> savePng(String name, Uint8List bytes) async {
    names.add(name);
    images.add(bytes);
    return reply;
  }
}

MonoBitmap _bitmap() {
  const width = 384, height = 40;
  final bits = Uint8List((width ~/ 8) * height)..fillRange(0, 48, 0xFF);
  return MonoBitmap(width: width, height: height, bits: bits);
}

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('pos-gallery'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('copies the PNG to the gallery and reports where it went', () async {
    final gallery = FakeGallery(const GallerySave(
      ok: true,
      location: 'Pictures/Lekka/receipt-A_2627_000123.png',
    ));
    final printer = FakePrinter(directory: dir, gallery: gallery);

    final result = await printer.printBitmap(
      _bitmap(),
      config: const PrinterConfig(),
      jobName: 'A/2627/000123',
    );

    expect(result.ok, isTrue);
    expect(result.artefactPath, 'Pictures/Lekka/receipt-A_2627_000123.png');
    expect(gallery.names, ['receipt-A_2627_000123.png']);
    // The same bytes as the private copy, which tests and debugging rely on.
    final private = File('${dir.path}/receipt-A_2627_000123.png');
    expect(gallery.images.single, private.readAsBytesSync());
    expect(File('${dir.path}/receipt-A_2627_000123.bin').existsSync(), isTrue);
  });

  test('a refused copy is a failure the owner can act on', () async {
    final printer = FakePrinter(
      directory: dir,
      gallery: FakeGallery(const GallerySave(ok: false, error: 'permission')),
    );

    final result = await printer.printBitmap(
      _bitmap(),
      config: const PrinterConfig(),
    );

    expect(result.ok, isFalse);
    expect(result.error, contains('Allow storage access'));
  });

  test('any other failed copy says so, with the cause', () async {
    final printer = FakePrinter(
      directory: dir,
      gallery: FakeGallery(
        const GallerySave(ok: false, error: 'MediaStore refused the file'),
      ),
    );

    final result = await printer.printBitmap(
      _bitmap(),
      config: const PrinterConfig(),
    );

    expect(result.ok, isFalse);
    expect(result.error, contains('Pictures'));
    expect(result.detail, 'MediaStore refused the file');
  });

  test('without a gallery (tests) it reports the private file', () async {
    final printer = FakePrinter(directory: dir);

    final result = await printer.printBitmap(
      _bitmap(),
      config: const PrinterConfig(),
    );

    expect(result.ok, isTrue);
    expect(result.artefactPath, startsWith(dir.path));
  });

  test('GallerySave.fromMap treats a missing reply as a failure', () {
    expect(GallerySave.fromMap(null).ok, isFalse);
    final ok = GallerySave.fromMap({'ok': true, 'location': 'Pictures/Lekka/x'});
    expect(ok.ok, isTrue);
    expect(ok.location, 'Pictures/Lekka/x');
  });
}
