/// Turns a [ReceiptDoc] into a 1-bit bitmap.
///
/// Rendered with `dart:ui` — the same text engine that draws the app — rather
/// than with the printer's built-in fonts or a bitmap-font package. That is not
/// a preference, it is the only thing that works:
///
///   - Thermal printers have no Telugu glyphs. A printer font would produce
///     boxes, or worse, silently nothing.
///   - Telugu needs real shaping: vowel signs reorder around consonants and
///     consonant clusters form conjuncts. Drawing glyph-by-glyph from a bitmap
///     font gets this wrong in ways that look almost right.
///   - The ₹ sign is missing from most printers' code pages too.
///
/// So every receipt is an image. The cost is a slower print and a bigger
/// payload; the benefit is that what the kitchen reads is what the screen
/// showed.
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import '../core/receipt.dart';
import '../theme/app_theme.dart';
import 'printer.dart';
import 'qr.dart';

/// Pixel metrics for an 80 mm head at 203 dpi (576 dots).
///
/// Layout scales off [width], so a 58 mm printer at 384 dots gets a narrower
/// receipt rather than a clipped one. Text does not scale down with it: on a
/// narrow head it keeps sizes of its own, and is drawn heavier and inked more
/// readily.
///
/// That is learned from a real 58 mm receipt. Scaled straight down, small
/// text came out about 12 dots tall at a regular weight, so its strokes were
/// about one dot wide and usually fell half on one dot and half on the next.
/// Each half was lighter than the cut-off and neither was burned: every 1
/// printed as an apostrophe, `l` and `I` vanished, and a GSTIN or a date was
/// no longer readable. 80 mm output is unchanged.
///
/// The sizes were then raised again after a 58 mm receipt on paper was still
/// too small to read comfortably: body text was about 18 dots tall where the
/// printer's own font is 24. It is 24 now, the same as a printer-font bill.
class ReceiptMetrics {
  const ReceiptMetrics({required this.width});

  final int width;

  double get scale => width / 576;

  /// Narrower than the 80 mm head this layout was drawn for.
  bool get narrow => width < 576;

  double get margin => 12 * scale;
  double get contentWidth => width - margin * 2;

  /// Text sizes in dots. On a narrow head these do not shrink with the paper:
  /// 24 dots is the height of the printer's own font, which is what a
  /// customer's eye is used to on a 58 mm bill. Long lines wrap sooner,
  /// which every text block already handles.
  double get normalSize => narrow ? 24 : 22 * scale;
  double get smallSize => narrow ? 21 : 18 * scale;
  double get largeSize => narrow ? 32 : 30 * scale;

  /// The token number: readable from across a counter.
  double get tokenSize => narrow ? 56 : 72 * scale;

  /// Between the columns of the item table.
  double get columnGap => narrow ? 12 : 12 * scale;

  /// Regular text on a narrow head is drawn semi-bold, so a stroke is
  /// wide enough to cover a whole dot. Bold stays bold.
  ui.FontWeight weight({required bool bold}) => bold
      ? ui.FontWeight.w700
      : (narrow ? ui.FontWeight.w600 : ui.FontWeight.w400);

  /// The luminance below which a pixel is burned, 0 to 255. The midpoint at
  /// 80 mm. Higher on a narrow head, so a stroke split across two dots still
  /// burns at least one of them: a slightly heavier character is readable,
  /// a missing stroke is not.
  int get inkThreshold => narrow ? 176 : 128;

  double get lineGap => 4 * scale;
  double get dividerThickness => 1.5 * scale;
  /// The UPI code. Not scaled down on a narrow head: at two thirds of the
  /// size each module is about 4 dots, which a phone in a dim shop can
  /// struggle to lock on to. 200 dots is 25 mm, and fits 58 mm paper.
  double get qrSize => narrow ? 200 : 200 * scale;
}

/// Renders [doc] to a 1-bit bitmap [width] dots across.
///
/// Must run on the platform thread with a Flutter binding available, which is
/// true in the app and in `flutter test`.
Future<MonoBitmap> renderReceipt(
  ReceiptDoc doc, {
  int width = 576,
}) async {
  final metrics = ReceiptMetrics(width: width);

  // Lay every block out first, so the canvas can be made exactly tall enough.
  // A receipt that is too short clips the total; one that is too long wastes
  // paper on every single bill.
  final laid = <_Laid>[];
  var y = metrics.margin;

  // The item table's number columns are as wide as their widest value on
  // this receipt, so they are measured across every row before any is laid.
  final columns = _ItemColumns.measure(
    doc.blocks.whereType<ItemRowBlock>(),
    metrics,
  );

  for (final block in doc.blocks) {
    final item = _layout(block, metrics, columns);
    laid.add(_Laid(item, y));
    y += item.height + metrics.lineGap;
  }
  final height = (y + metrics.margin).ceil();

  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);

  // White paper. Everything is drawn black; the threshold below turns grey
  // antialiasing into ink or nothing.
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = const ui.Color(0xFFFFFFFF),
  );

  for (final entry in laid) {
    entry.item.paint(canvas, entry.y, metrics);
  }

  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  picture.dispose();
  image.dispose();

  if (data == null) {
    throw StateError('Could not read the rendered receipt back.');
  }

  return _threshold(
    data.buffer.asUint8List(),
    width,
    height,
    metrics.inkThreshold,
  );
}

/// Converts RGBA to one bit per pixel.
///
/// A thermal head is binary: a dot is burned or it is not. Antialiased grey
/// has to become one or the other, at [threshold]; see
/// [ReceiptMetrics.inkThreshold] for why it is not always the midpoint.
/// Rows are padded to whole bytes, which is what the raster commands expect.
MonoBitmap _threshold(
  Uint8List rgba,
  int width,
  int height,
  int threshold,
) {
  final bytesPerRow = (width + 7) ~/ 8;
  final bits = Uint8List(bytesPerRow * height);

  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final i = (y * width + x) * 4;
      // Luminance, not a plain average: green carries most of the perceived
      // brightness, and antialiased text looks wrong without this.
      final luma = 0.299 * rgba[i] + 0.587 * rgba[i + 1] + 0.114 * rgba[i + 2];
      if (luma < threshold) {
        bits[y * bytesPerRow + (x >> 3)] |= 0x80 >> (x & 7);
      }
    }
  }

  return MonoBitmap(width: width, height: height, bits: bits);
}

class _Laid {
  const _Laid(this.item, this.y);
  final _Item item;
  final double y;
}

abstract class _Item {
  double get height;
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m);
}

_Item _layout(ReceiptBlock block, ReceiptMetrics m, _ItemColumns columns) =>
    switch (block) {
      TextLine() => _TextItem.single(block, m),
      TwoColumn() => _TwoColumnItem(block, m),
      ItemHeaderBlock() => _ItemHeaderItem(columns, m),
      ItemRowBlock() => _ItemRowItem(block, columns, m),
      DividerBlock() => _DividerItem(m),
      SpacerBlock(:final lines) => _SpacerItem(lines * m.normalSize * 0.5),
      QrBlock() => _QrItem(block, m),
      RulerBlock() => _RulerItem(m),
    };

double _sizeFor(TextScale scale, ReceiptMetrics m) => switch (scale) {
      TextScale.small => m.smallSize,
      TextScale.normal => m.normalSize,
      TextScale.large => m.largeSize,
      TextScale.token => m.tokenSize,
    };

ui.Paragraph _paragraph(
  String text, {
  required ReceiptMetrics m,
  required double size,
  required bool bold,
  required double maxWidth,
  ui.TextAlign align = ui.TextAlign.left,
}) {
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle(
    textAlign: align,
    fontFamily: kFontFamily,
    fontSize: size,
    fontWeight: m.weight(bold: bold),
    // Receipts are read in a hurry, often in poor light.
    height: 1.25,
  ))
    ..pushStyle(ui.TextStyle(
      color: const ui.Color(0xFF000000),
      fontFamily: kFontFamily,
      fontSize: size,
      fontWeight: m.weight(bold: bold),
    ))
    ..addText(text);

  return builder.build()
    ..layout(ui.ParagraphConstraints(width: maxWidth));
}

class _TextItem implements _Item {
  _TextItem(this.paragraph);

  factory _TextItem.single(TextLine line, ReceiptMetrics m) {
    final align = switch (line.align) {
      Align.left => ui.TextAlign.left,
      Align.centre => ui.TextAlign.center,
      Align.right => ui.TextAlign.right,
    };
    return _TextItem(_paragraph(
      m: m,
      line.text,
      size: _sizeFor(line.scale, m),
      bold: line.bold,
      maxWidth: m.contentWidth,
      align: align,
    ));
  }

  final ui.Paragraph paragraph;

  @override
  double get height => paragraph.height;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) =>
      canvas.drawParagraph(paragraph, ui.Offset(m.margin, y));
}

/// Left label, right amount. The amount is laid out at its natural width and
/// right-aligned, so columns of figures line up even with long labels.
class _TwoColumnItem implements _Item {
  _TwoColumnItem(TwoColumn block, ReceiptMetrics m)
      : _m = m {
    final size = _sizeFor(block.scale, m);
    // The right column gets what it needs; the left takes the rest and wraps.
    final rightWidth = m.contentWidth * 0.42;
    _right = _paragraph(
      m: m,
      block.right,
      size: size,
      bold: block.bold,
      maxWidth: rightWidth,
      align: ui.TextAlign.right,
    );
    _left = _paragraph(
      m: m,
      block.left,
      size: size,
      bold: block.bold,
      maxWidth: m.contentWidth - rightWidth - 4 * m.scale,
    );
  }

  final ReceiptMetrics _m;
  late final ui.Paragraph _left;
  late final ui.Paragraph _right;

  @override
  double get height =>
      _left.height > _right.height ? _left.height : _right.height;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) {
    canvas
      ..drawParagraph(_left, ui.Offset(m.margin, y))
      ..drawParagraph(
        _right,
        ui.Offset(m.width - m.margin - _right.width, y),
      );
    assert(_m.width == m.width);
  }
}

/// The widths of the item table's columns, shared by its heading and every
/// row so the figures line up.
///
/// Quantity, price and amount are each as wide as the widest value in that
/// column on this receipt, or its heading if that is wider. The item name
/// takes what is left and wraps within it, the way a printed bill does.
class _ItemColumns {
  _ItemColumns._({
    required this.qty,
    required this.price,
    required this.amount,
    required this.gap,
    required this.name,
  });

  factory _ItemColumns.measure(
    Iterable<ItemRowBlock> rows,
    ReceiptMetrics m,
  ) {
    double widest(String heading, Iterable<String> values) {
      var w = _measure(heading, m, bold: true);
      for (final v in values) {
        final vw = _measure(v, m, bold: false);
        if (vw > w) w = vw;
      }
      return w.ceilToDouble();
    }

    final qty = widest(_qtyHeading, rows.map((r) => '${r.qty}'));
    final price = widest(_priceHeading, rows.map((r) => r.unitPrice));
    final amount = widest(_amountHeading, rows.map((r) => r.amount));
    final gap = m.columnGap;
    return _ItemColumns._(
      qty: qty,
      price: price,
      amount: amount,
      gap: gap,
      name: m.contentWidth - qty - price - amount - gap * 3,
    );
  }

  static const _qtyHeading = 'Qty';
  static const _priceHeading = 'Price';
  static const _amountHeading = 'Amount';

  final double name;
  final double qty;
  final double price;
  final double amount;
  final double gap;

  double qtyLeft(ReceiptMetrics m) => m.margin + name + gap;
  double priceLeft(ReceiptMetrics m) => qtyLeft(m) + qty + gap;
  double amountLeft(ReceiptMetrics m) => priceLeft(m) + price + gap;
}

/// How wide [text] is at the item table's size, on one line.
double _measure(String text, ReceiptMetrics m, {required bool bold}) =>
    _paragraph(
      text,
      m: m,
      size: m.normalSize,
      bold: bold,
      maxWidth: double.infinity,
    ).maxIntrinsicWidth;

/// One row of the table: a name and three right-aligned figures.
///
/// Shared by the heading and the item rows, which differ only in weight and
/// in what is under the name.
class _TableRow {
  _TableRow({
    required String name,
    required String qty,
    required String price,
    required String amount,
    required bool bold,
    required _ItemColumns columns,
    required ReceiptMetrics m,
    String? under,
  }) : _columns = columns {
    ui.Paragraph figure(String text, double width) => _paragraph(
          text,
          m: m,
          size: m.normalSize,
          bold: bold,
          maxWidth: width,
          align: ui.TextAlign.right,
        );

    _name = _paragraph(
      name,
      m: m,
      size: m.normalSize,
      bold: bold,
      maxWidth: columns.name,
    );
    _under = under == null
        ? null
        : _paragraph(
            under,
            m: m,
            size: m.smallSize,
            bold: false,
            maxWidth: columns.name,
          );
    _qty = figure(qty, columns.qty);
    _price = figure(price, columns.price);
    _amount = figure(amount, columns.amount);
  }

  final _ItemColumns _columns;
  late final ui.Paragraph _name;
  late final ui.Paragraph? _under;
  late final ui.Paragraph _qty;
  late final ui.Paragraph _price;
  late final ui.Paragraph _amount;

  double get height {
    final left = _name.height + (_under?.height ?? 0);
    return left > _amount.height ? left : _amount.height;
  }

  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) {
    final c = _columns;
    canvas
      ..drawParagraph(_name, ui.Offset(m.margin, y))
      ..drawParagraph(_qty, ui.Offset(c.qtyLeft(m), y))
      ..drawParagraph(_price, ui.Offset(c.priceLeft(m), y))
      ..drawParagraph(_amount, ui.Offset(c.amountLeft(m), y));
    if (_under != null) {
      canvas.drawParagraph(_under, ui.Offset(m.margin, y + _name.height));
    }
  }
}

/// `Item            Qty   Price   Amount`
class _ItemHeaderItem implements _Item {
  _ItemHeaderItem(_ItemColumns columns, ReceiptMetrics m)
      : _row = _TableRow(
          name: 'Item',
          qty: _ItemColumns._qtyHeading,
          price: _ItemColumns._priceHeading,
          amount: _ItemColumns._amountHeading,
          bold: true,
          columns: columns,
          m: m,
        );

  final _TableRow _row;

  @override
  double get height => _row.height;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) =>
      _row.paint(canvas, y, m);
}

/// `Chicken Dum        2  240.00   480.00`
/// `Biryani`
/// `చికెన్ దమ్ బిర్యానీ`
class _ItemRowItem implements _Item {
  _ItemRowItem(ItemRowBlock block, _ItemColumns columns, ReceiptMetrics m)
      : _row = _TableRow(
          name: block.name,
          under: block.nameTe == null || block.nameTe!.isEmpty
              ? null
              : block.nameTe,
          qty: '${block.qty}',
          price: block.unitPrice,
          amount: block.amount,
          bold: false,
          columns: columns,
          m: m,
        );

  final _TableRow _row;

  @override
  double get height => _row.height;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) =>
      _row.paint(canvas, y, m);
}

class _DividerItem implements _Item {
  _DividerItem(this.m);
  final ReceiptMetrics m;

  @override
  double get height => m.dividerThickness + 4 * m.scale;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics metrics) {
    canvas.drawRect(
      ui.Rect.fromLTWH(
        metrics.margin,
        y + 2 * metrics.scale,
        metrics.contentWidth,
        metrics.dividerThickness,
      ),
      ui.Paint()..color = const ui.Color(0xFF000000),
    );
  }
}

/// A full-width ruler with a tick every 10% and a taller one at the halfway
/// mark, so a mis-set width is obvious at a glance.
class _RulerItem implements _Item {
  _RulerItem(this.m);
  final ReceiptMetrics m;

  @override
  double get height => 16 * m.scale;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics metrics) {
    final paint = ui.Paint()..color = const ui.Color(0xFF000000);
    final baseline = y + 12 * metrics.scale;
    final thickness = 1.5 * metrics.scale;

    // The baseline runs the exact printable width, edge to edge.
    canvas.drawRect(
      ui.Rect.fromLTWH(
        metrics.margin,
        baseline,
        metrics.contentWidth,
        thickness,
      ),
      paint,
    );

    for (var i = 0; i <= 10; i++) {
      final tall = i == 0 || i == 5 || i == 10;
      final tickHeight = (tall ? 12 : 6) * metrics.scale;
      final x = metrics.margin +
          metrics.contentWidth * (i / 10) -
          (i == 10 ? thickness : 0);
      canvas.drawRect(
        ui.Rect.fromLTWH(x, baseline - tickHeight, thickness, tickHeight),
        paint,
      );
    }
  }
}

class _SpacerItem implements _Item {
  _SpacerItem(this.height);
  @override
  final double height;
  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) {}
}

class _QrItem implements _Item {
  _QrItem(this.block, ReceiptMetrics m)
      : _matrix = QrMatrix.encode(block.data),
        _size = m.qrSize,
        _caption = block.caption == null
            ? null
            : _paragraph(
                m: m,
                block.caption!,
                size: m.smallSize,
                bold: false,
                maxWidth: m.contentWidth,
                align: ui.TextAlign.center,
              );

  final QrBlock block;
  final QrMatrix _matrix;
  final double _size;
  final ui.Paragraph? _caption;

  @override
  double get height => _size + (_caption?.height ?? 0) + 4;

  @override
  void paint(ui.Canvas canvas, double y, ReceiptMetrics m) {
    final size = _size;
    final cell = size / _matrix.size;
    final left = (m.width - size) / 2;
    final paint = ui.Paint()..color = const ui.Color(0xFF000000);

    for (var row = 0; row < _matrix.size; row++) {
      for (var col = 0; col < _matrix.size; col++) {
        if (!_matrix.isDark(row, col)) continue;
        canvas.drawRect(
          ui.Rect.fromLTWH(
            left + col * cell,
            y + row * cell,
            // A hair over, so neighbouring cells never leave a white seam that
            // a scanner reads as a gap.
            cell + 0.5,
            cell + 0.5,
          ),
          paint,
        );
      }
    }

    if (_caption != null) {
      canvas.drawParagraph(_caption, ui.Offset(m.margin, y + size + 4));
    }
  }
}
