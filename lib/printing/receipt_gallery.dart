/// Puts receipt images where the owner can see them: Pictures/Lekka.
///
/// The "Save to a file" printer writes into the app's private folder first
/// (tests read from there, and the `.bin` debug file stays there). Without
/// this copy, the images sit under Android/data/..., which Gallery never shows
/// and most file managers cannot open on Android 11 and later.
library;

import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// What one save came back with.
class GallerySave {
  const GallerySave({required this.ok, this.location = '', this.error = ''});

  final bool ok;

  /// Where it went, as the owner would find it, e.g. `Pictures/Lekka/x.png`.
  final String location;

  /// `permission` when Android 9 or older has not granted storage access.
  final String error;

  static GallerySave fromMap(Object? raw) {
    final map = (raw as Map?) ?? const {};
    return GallerySave(
      ok: map['ok'] == true,
      location: (map['location'] as String?) ?? '',
      error: (map['error'] as String?) ?? 'no reply',
    );
  }
}

abstract class ReceiptGallery {
  Future<GallerySave> savePng(String name, Uint8List bytes);
}

/// The app's native implementation (`ReceiptGalleryChannel.kt`).
class MethodChannelReceiptGallery implements ReceiptGallery {
  const MethodChannelReceiptGallery();

  static const _channel = MethodChannel('lekka/receipt_gallery');

  @override
  Future<GallerySave> savePng(String name, Uint8List bytes) async {
    var result = await _save(name, bytes);

    // Android 9 and older only. Newer versions never answer "permission".
    if (!result.ok && result.error == 'permission') {
      final status = await Permission.storage.request();
      if (!status.isGranted) {
        return const GallerySave(ok: false, error: 'permission');
      }
      result = await _save(name, bytes);
    }
    return result;
  }

  Future<GallerySave> _save(String name, Uint8List bytes) async {
    final raw = await _channel.invokeMethod<Object?>('savePng', {
      'name': name,
      'bytes': bytes,
    });
    return GallerySave.fromMap(raw);
  }
}
