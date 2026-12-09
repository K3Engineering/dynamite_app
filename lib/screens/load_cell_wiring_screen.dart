import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../widgets/info_cards.dart';
import '../widgets/wide_layout.dart';

const double _kSideBySideWidth = 500;

/// Static hardware reference pushed from [DevicesTab]: pinout and mating
/// orientation for the 4-pin 2.54 mm pluggable terminal block.
class LoadCellWiringScreen extends StatelessWidget {
  const new({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Load cell wiring')),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => ListView(
            padding: EdgeInsets.symmetric(
              horizontal: contentSideInset(constraints.maxWidth),
              vertical: 16,
            ),
            children: const [
              _PinoutCard(),
              SizedBox(height: 16),
              _MatingCard(),
              SizedBox(height: 16),
              _WirePrepCard(),
            ],
          ),
        ),
      ),
    );
  }
}

typedef _PinSpec = ({
  int number,
  String wireLabel,
  String signal,
  List<_WireSwatchStyle> swatches,
});

/// Fill and outline for one conductor's insulation in [_PinRow] and the
/// painters; [highlight] adds a specular streak for clear shield tubing.
typedef _WireSwatchStyle = ({Color fill, Color border, bool highlight});

const _blackWire = (
  fill: Color(0xFF1C1C1C),
  border: Color(0xFF607D8B),
  highlight: false,
);
const _clearWire = (
  fill: Color(0xFFCFD8DC),
  border: Color(0xFF78909C),
  highlight: true,
);
const _whiteWire = (
  fill: Color(0xFFFAFAFA),
  border: Color(0xFF78909C),
  highlight: false,
);
const _greenWire = (
  fill: Color(0xFF00A86B),
  border: Color(0xFF006940),
  highlight: false,
);
const _redWire = (
  fill: Color(0xFFE53935),
  border: Color(0xFF8E1B1B),
  highlight: false,
);

/// Left-to-right terminal order facing the screw side with the keyed nose up.
const List<_PinSpec> _pins = [
  (
    number: 1,
    wireLabel: 'Black & Clear',
    signal: 'EXC- / GND / SHIELD',
    swatches: [_blackWire, _clearWire],
  ),
  (number: 2, wireLabel: 'White', signal: 'SIG-', swatches: [_whiteWire]),
  (number: 3, wireLabel: 'Green', signal: 'SIG+', swatches: [_greenWire]),
  (number: 4, wireLabel: 'Red', signal: 'EXC+', swatches: [_redWire]),
];

class _PinoutCard extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    final diagram = Column(
      mainAxisSize: .min,
      children: [
        Semantics(
          image: true,
          label:
              'Front view of 4-pin green terminal block plug with screws '
              'facing forward, keyed nose up, and wires 1 to 4 from left to '
              'right: black and clear, white, green, red',
          child: const FittedBox(
            fit: .scaleDown,
            child: SizedBox(
              width: 188,
              height: 212,
              child: CustomPaint(painter: _PlugFrontPainter()),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Screws facing you, wires at the bottom',
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
          textAlign: .center,
        ),
      ],
    );

    final pinRows = Column(
      mainAxisSize: .min,
      children: [
        for (int i = 0; i < _pins.length; ++i) ...[
          if (i > 0) const SizedBox(height: 8),
          _PinRow(pin: _pins[i]),
        ],
      ],
    );

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: .start,
          children: [
            Text('Terminal block pinout', style: theme.textTheme.titleSmall),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth >= _kSideBySideWidth) {
                  return Row(
                    crossAxisAlignment: .center,
                    children: [
                      diagram,
                      const SizedBox(width: 20),
                      Expanded(child: pinRows),
                    ],
                  );
                }
                return Column(
                  crossAxisAlignment: .stretch,
                  children: [
                    Center(child: diagram),
                    const SizedBox(height: 16),
                    pinRows,
                  ],
                );
              },
            ),
            const SizedBox(height: 12),
            Text(
              'Tighten all four screws firmly onto the stripped wire — loose '
              'clamps can cause intermittent contact or lost signal.',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'If signal inversion is desired, you can use the Inverted '
              'setting in the load cell editor instead of having to swap '
              'SIG+ and SIG-',
              style: theme.textTheme.bodyMedium,
            ),
          ],
        ),
      ),
    );
  }
}

class _PinRow extends StatelessWidget {
  const new({required this.pin});

  final _PinSpec pin;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            SizedBox(
              width: 20,
              child: Text(
                '${pin.number}',
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: .w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            SizedBox(
              width: 30,
              child: Row(
                children: [
                  for (int i = 0; i < pin.swatches.length; ++i) ...[
                    if (i > 0) const SizedBox(width: 4),
                    _WireDot(style: pin.swatches[i]),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: .start,
                mainAxisSize: .min,
                children: [
                  Text(
                    pin.wireLabel,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: .w500,
                    ),
                  ),
                  Text(
                    pin.signal,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.primary,
                      fontWeight: .w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WireDot extends StatelessWidget {
  const new({required this.style});

  final _WireSwatchStyle style;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 12,
      height: 12,
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: .circle,
          color: style.highlight ? null : style.fill,
          gradient: style.highlight
              ? LinearGradient(
                  begin: .topLeft,
                  end: .bottomRight,
                  colors: [Colors.white, style.fill],
                )
              : null,
          border: Border.all(color: style.border),
        ),
      ),
    );
  }
}

class _MatingCard extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final labelStyle =
        theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant) ??
        TextStyle(fontSize: 11, color: scheme.onSurfaceVariant);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: .start,
          children: [
            Text('Pluggable terminal block', style: theme.textTheme.titleSmall),
            const SizedBox(height: 12),
            Center(
              child: Semantics(
                image: true,
                label:
                    'Side view showing the terminal block plug oriented with '
                    'screws facing up, unplugging from and inserting '
                    'horizontally into the shrouded socket on the sampler '
                    'board',
                child: FittedBox(
                  fit: .scaleDown,
                  child: SizedBox(
                    width: 288,
                    height: 124,
                    child: CustomPaint(
                      painter: _PlugMatingPainter(
                        wallColor: scheme.outline,
                        pcbColor: scheme.outlineVariant,
                        arrowColor: scheme.primary,
                        labelStyle: labelStyle,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'The green terminal block ships seated in the sampler. It can '
              'pull straight out for easier wiring or to swap load cells, '
              'and reinserts with the screws facing up (keyed — fits one '
              'way).',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'The friction fit is very stiff — unplugging and seating both '
              'require firm force.',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Standard 2.54 mm (0.1") female header connectors '
              'also fit the socket when the terminal block is unplugged',
              style: theme.textTheme.bodyMedium,
            ),
          ],
        ),
      ),
    );
  }
}

class _WirePrepCard extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: .start,
          children: [
            Text('Wire preparation', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            infoRow('Strip length', '5–6 mm'),
            infoRow('Wire gauge', '26–20 AWG'),
            infoRow('Screw', 'M1.6 slotted (0.1 N·m max)'),
            infoRow('Pitch', '2.54 mm (0.1")'),
          ],
        ),
      ),
    );
  }
}

const Color _kHousingMid = Color(0xFF4EB87B);
const Color _kHousingNose = Color(0xFF43AB6F);
const Color _kHousingLight = Color(0xFF65CE91);
const Color _kHousingRecess = Color(0xFF2D8754);
const Color _kHousingStroke = Color(0xFF216B41);
const Color _kMetalFill = Color(0xFFCFD8DC);
const Color _kMetalStroke = Color(0xFF546E7A);

/// Front face of the 4-pole 2.54 mm plug (C2927485, 10.76 × 13.15 mm:
/// 5.85 mm keyed nose over 7.30 mm M1.6 screw body) at ~11 px/mm.
class _PlugFrontPainter extends CustomPainter {
  const new();

  static const _poleCenters = <double>[52, 80, 108, 136];
  static const _slotAngles = <double>[0.52, 0.78, -0.44, 0.0];

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint();
    final stroke = Paint()
      ..style = .stroke
      ..color = _kHousingStroke
      ..strokeWidth = 1.5;
    final detailStroke = Paint()
      ..style = .stroke
      ..color = _kHousingStroke
      ..strokeWidth = 1.1;

    _paintConductor(canvas, 49.5, 48.5);
    _paintConductor(canvas, 55.5, 56.5);
    _paintConductor(canvas, 80, 80);
    _paintConductor(canvas, 108, 108);
    _paintConductor(canvas, 136, 136);

    _paintWire(canvas, startX: 48.5, endX: 50, style: _blackWire);
    _paintWire(canvas, startX: 56.5, endX: 59, style: _clearWire);
    _paintWire(canvas, startX: 80, endX: 79, style: _whiteWire);
    _paintWire(canvas, startX: 108, endX: 105, style: _greenWire);
    _paintWire(canvas, startX: 136, endX: 128, style: _redWire);

    final nose = RRect.fromRectAndCorners(
      const Rect.fromLTWH(38, 8, 112, 52),
      topLeft: const Radius.circular(2),
      topRight: const Radius.circular(2),
    );
    fill.color = _kHousingNose;
    canvas.drawRRect(nose, fill);
    canvas.drawRRect(nose, stroke);

    fill.color = _kHousingLight;
    for (final cx in _poleCenters) {
      final lug = RRect.fromRectAndRadius(
        Rect.fromLTWH(cx - 4.25, 12, 8.5, 20),
        const Radius.circular(0.75),
      );
      canvas.drawRRect(lug, fill);
      canvas.drawRRect(lug, detailStroke);
    }

    const pinTextStyle = TextStyle(
      fontSize: 11,
      fontWeight: .w700,
      color: Color(0xFF0E3821),
    );
    for (int i = 0; i < _poleCenters.length; ++i) {
      final tp = TextPainter(
        text: TextSpan(text: '${i + 1}', style: pinTextStyle),
        textDirection: .ltr,
      )..layout();
      tp.paint(canvas, Offset(_poleCenters[i] - tp.width / 2, 39));
    }

    final body = RRect.fromRectAndRadius(
      const Rect.fromLTWH(34, 60, 120, 66),
      const Radius.circular(2),
    );
    fill.color = _kHousingMid;
    canvas.drawRRect(body, fill);

    // Concentric R=16 arches around each screw well (cy=85) step back above
    // the proud cylindrical screw bosses; adjacent poles meet at y=77.25.
    final scallopLine = Path()
      ..moveTo(34, 77.25)
      ..lineTo(38, 77.25);
    for (int i = 0; i < _poleCenters.length; ++i) {
      scallopLine.arcToPoint(
        Offset(66.0 + i * 28.0, 77.25),
        radius: const Radius.circular(16),
      );
    }
    scallopLine.lineTo(154, 77.25);

    final shoulderRecess = Path.from(scallopLine)
      ..lineTo(154, 64.5)
      ..lineTo(34, 64.5)
      ..close();
    fill.color = _kHousingNose;
    canvas.drawPath(shoulderRecess, fill);

    fill.color = _kHousingLight;
    canvas.drawRect(const Rect.fromLTWH(34.75, 60.75, 118.5, 3.75), fill);
    canvas.drawLine(
      const Offset(34, 64.5),
      const Offset(154, 64.5),
      detailStroke,
    );
    canvas.drawPath(
      scallopLine,
      Paint()
        ..style = .stroke
        ..color = _kHousingStroke
        ..strokeWidth = 1.2
        ..strokeJoin = .round,
    );
    canvas.drawRRect(body, stroke);

    final slotPaint = Paint()
      ..color = const Color(0xFF37474F)
      ..strokeWidth = 2.1
      ..strokeCap = .round;
    final metalBorder = Paint()
      ..style = .stroke
      ..color = _kMetalStroke
      ..strokeWidth = 1;
    final winStroke = Paint()
      ..style = .stroke
      ..color = _kHousingStroke
      ..strokeWidth = 1;

    for (int i = 0; i < _poleCenters.length; ++i) {
      final cx = _poleCenters[i];
      const cy = 85.0;
      fill.color = _kHousingRecess;
      canvas.drawCircle(Offset(cx, cy), 9.8, fill);
      fill.color = _kMetalFill;
      canvas.drawCircle(Offset(cx, cy), 7.5, fill);
      canvas.drawCircle(Offset(cx, cy), 7.5, metalBorder);

      final dx = math.cos(_slotAngles[i]) * 6.2;
      final dy = math.sin(_slotAngles[i]) * 6.2;
      canvas.drawLine(
        Offset(cx - dx, cy - dy),
        Offset(cx + dx, cy + dy),
        slotPaint,
      );

      final win = RRect.fromRectAndRadius(
        Rect.fromLTWH(cx - 6, 104, 12, 11),
        const Radius.circular(1),
      );
      fill.color = _kHousingRecess;
      canvas.drawRRect(win, fill);
      canvas.drawRRect(win, winStroke);
      fill.color = _kMetalFill.withValues(alpha: 0.75);
      canvas.drawRect(Rect.fromLTWH(cx - 4, 108, 8, 4), fill);
    }
  }

  static void _paintConductor(Canvas canvas, double topX, double bottomX) {
    final outer = Paint()
      ..color = _kMetalStroke
      ..strokeWidth = 4.2
      ..strokeCap = .round;
    final inner = Paint()
      ..color = _kMetalFill
      ..strokeWidth = 2.6
      ..strokeCap = .round;
    final p0 = Offset(topX, 125);
    final p1 = Offset(bottomX, 138);
    canvas.drawLine(p0, p1, outer);
    canvas.drawLine(p0, p1, inner);
  }

  static void _paintWire(
    Canvas canvas, {
    required double startX,
    required double endX,
    required _WireSwatchStyle style,
  }) {
    final path = Path()
      ..moveTo(startX, 138)
      ..cubicTo(startX, 162, endX - (endX - startX) * 0.2, 182, endX, 205);
    final paint = Paint()
      ..style = .stroke
      ..strokeCap = .round;

    paint
      ..color = style.border
      ..strokeWidth = 7.0;
    canvas.drawPath(path, paint);

    paint
      ..color = style.fill
      ..strokeWidth = 5.0;
    canvas.drawPath(path, paint);

    if (style.highlight) {
      paint
        ..color = Colors.white.withValues(alpha: 0.85)
        ..strokeWidth = 1.6;
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(_PlugFrontPainter oldDelegate) => false;
}

/// Side view of the 13.15 × 10.50 mm plug (C2927485, left, screws up, with
/// cutaway screw well) mating with the right-angle 10.10 × 8.10 mm shrouded
/// PCB header and its 0.80 mm square post (right), at ~6.7 px/mm.
class _PlugMatingPainter extends CustomPainter {
  const new({
    required this.wallColor,
    required this.pcbColor,
    required this.arrowColor,
    required this.labelStyle,
  });

  final Color wallColor;
  final Color pcbColor;
  final Color arrowColor;
  final TextStyle labelStyle;

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint();
    final housingStroke = Paint()
      ..style = .stroke
      ..color = _kHousingStroke
      ..strokeWidth = 1.5
      ..strokeJoin = .round;

    const wireColors = [_redWire, _greenWire, _whiteWire, _blackWire];
    for (int i = 0; i < wireColors.length; ++i) {
      final y = 53.5 + i * 5.5;
      final border = Paint()
        ..color = wireColors[i].border
        ..strokeWidth = 4.6
        ..strokeCap = .round;
      final core = Paint()
        ..color = wireColors[i].fill
        ..strokeWidth = 3.0
        ..strokeCap = .round;
      canvas.drawLine(Offset(14, y), Offset(60, y), border);
      canvas.drawLine(Offset(14, y), Offset(60, y), core);
    }

    final lugRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(126, 27.5, 13, 8.5),
      const Radius.circular(0.75),
    );
    fill.color = _kHousingLight;
    canvas.drawRRect(lugRect, fill);
    canvas.drawRRect(
      lugRect,
      Paint()
        ..style = .stroke
        ..color = _kHousingStroke
        ..strokeWidth = 1.2,
    );

    // C2927485 side profile oriented with screws up (y=26), 5.85 mm mating
    // nose right (x=103..142), wire-entry relief left (x=54..62.5), and
    // chamfered lower shoulder bottom-right.
    final plugPath = Path()
      ..moveTo(58.5, 26)
      ..lineTo(99.5, 26)
      ..lineTo(99.5, 29.5)
      ..lineTo(103, 29.5)
      ..lineTo(103, 35.5)
      ..lineTo(142, 35.5)
      ..lineTo(142, 68.5)
      ..lineTo(136, 68.5)
      ..quadraticBezierTo(136, 73, 133, 73)
      ..lineTo(124, 73)
      ..quadraticBezierTo(121.5, 75.6, 119, 73)
      ..lineTo(103, 73)
      ..lineTo(103, 78.5)
      ..lineTo(99.5, 78.5)
      ..lineTo(89, 96.5)
      ..lineTo(54, 96.5)
      ..lineTo(54, 61)
      ..lineTo(56.2, 61)
      ..lineTo(62.5, 31)
      ..lineTo(58.5, 31)
      ..close();
    fill.color = _kHousingMid;
    canvas.drawPath(plugPath, fill);

    final nosePath = Path()
      ..moveTo(103, 35.5)
      ..lineTo(142, 35.5)
      ..lineTo(142, 68.5)
      ..lineTo(136, 68.5)
      ..quadraticBezierTo(136, 73, 133, 73)
      ..lineTo(124, 73)
      ..quadraticBezierTo(121.5, 75.6, 119, 73)
      ..lineTo(103, 73)
      ..close();
    fill.color = _kHousingNose;
    canvas.drawPath(nosePath, fill);
    canvas.drawLine(
      const Offset(103, 35.5),
      const Offset(103, 73),
      Paint()
        ..color = _kHousingStroke
        ..strokeWidth = 1.2,
    );

    final skirtCrease = Path()
      ..moveTo(62.5, 31)
      ..lineTo(62.5, 91.5)
      ..lineTo(54, 91.5);
    canvas.drawPath(
      skirtCrease,
      Paint()
        ..style = .stroke
        ..color = _kHousingStroke.withValues(alpha: 0.75)
        ..strokeWidth = 1,
    );
    canvas.drawPath(plugPath, housingStroke);

    fill.color = _kHousingRecess;
    canvas.drawRect(const Rect.fromLTWH(73, 26.75, 14, 13.5), fill);
    fill.color = _kMetalFill;
    canvas.drawRect(const Rect.fromLTWH(74.5, 29, 11, 5), fill);
    canvas.drawRect(
      const Rect.fromLTWH(74.5, 29, 11, 5),
      Paint()
        ..style = .stroke
        ..color = _kMetalStroke
        ..strokeWidth = 1,
    );

    _paintLabel(canvas, 'Screws up', centerX: 80, topY: 6);
    final tickPaint = Paint()
      ..color = labelStyle.color ?? wallColor
      ..strokeWidth = 1.2
      ..strokeCap = .round;
    canvas.drawLine(const Offset(80, 20.5), const Offset(80, 24.5), tickPaint);

    final arrowPaint = Paint()
      ..color = arrowColor
      ..strokeWidth = 2
      ..strokeCap = .round
      ..strokeJoin = .round
      ..style = .stroke;
    canvas.drawLine(
      const Offset(151.5, 54.5),
      const Offset(178.5, 54.5),
      arrowPaint,
    );
    final heads = Path()
      ..moveTo(157, 49)
      ..lineTo(151, 54.5)
      ..lineTo(157, 60)
      ..moveTo(173, 49)
      ..lineTo(179, 54.5)
      ..lineTo(173, 60);
    canvas.drawPath(heads, arrowPaint);

    final wallPaint = Paint()
      ..color = wallColor
      ..strokeWidth = 3
      ..strokeCap = .round;
    canvas.drawLine(const Offset(188, 16), const Offset(188, 24), wallPaint);
    canvas.drawLine(const Offset(188, 86), const Offset(188, 112), wallPaint);

    fill.color = pcbColor;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(192, 91, 84, 6),
        const Radius.circular(1.5),
      ),
      fill,
    );
    _paintLabel(canvas, 'Sampler', centerX: 232, topY: 6);

    fill.color = _kHousingRecess;
    canvas.drawRect(const Rect.fromLTWH(194, 25, 68, 58), fill);

    final pinOuter = Paint()
      ..color = _kMetalStroke
      ..strokeWidth = 5
      ..strokeCap = .square
      ..strokeJoin = .miter
      ..style = .stroke;
    final pinInner = Paint()
      ..color = _kMetalFill
      ..strokeWidth = 3
      ..strokeCap = .square
      ..strokeJoin = .miter
      ..style = .stroke;
    final pinPath = Path()
      ..moveTo(202, 54.5)
      ..lineTo(244, 54.5)
      ..lineTo(244, 105);
    canvas.drawPath(pinPath, pinOuter);
    canvas.drawPath(pinPath, pinInner);

    // Stepped upper shroud wall leaves the keying notch (y=27.5..35.5) open
    // from the mouth to x=235 so it visibly receives the nose's front-tip lug.
    final shroudWall = Path()
      ..moveTo(194, 25)
      ..lineTo(262, 25)
      ..lineTo(262, 91)
      ..lineTo(255, 91)
      ..lineTo(255, 83)
      ..lineTo(202, 83)
      ..lineTo(202, 91)
      ..lineTo(194, 91)
      ..lineTo(194, 75)
      ..lineTo(252, 75)
      ..lineTo(252, 35.5)
      ..lineTo(235, 35.5)
      ..lineTo(235, 27.5)
      ..lineTo(194, 27.5)
      ..close();
    fill.color = _kHousingNose;
    canvas.drawPath(shroudWall, fill);
    canvas.drawPath(shroudWall, housingStroke);
  }

  void _paintLabel(
    Canvas canvas,
    String text, {
    required double centerX,
    required double topY,
  }) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: labelStyle),
      textDirection: .ltr,
    )..layout();
    tp.paint(canvas, Offset(centerX - tp.width / 2, topY));
  }

  @override
  bool shouldRepaint(_PlugMatingPainter old) =>
      old.wallColor != wallColor ||
      old.pcbColor != pcbColor ||
      old.arrowColor != arrowColor ||
      old.labelStyle != labelStyle;
}
