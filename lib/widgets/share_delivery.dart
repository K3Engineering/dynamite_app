import 'package:flutter/widgets.dart';

import '../services/export_delivery.dart';

/// [shareExport] as an [ExportDelivery], centered in the view containing
/// [context]. Geometry is resolved at delivery, after any export dialogs.
ExportDelivery shareDelivery(String dialogTitle, BuildContext context) =>
    (artifact) => shareExport(
      artifact,
      dialogTitle: dialogTitle,
      anchor: shareAnchorFor(context),
    );

/// A small rect at the view's center positions iPad popovers and macOS share
/// menus without depending on button geometry that may change during export.
@visibleForTesting
Rect shareAnchorFor(BuildContext context) => Rect.fromCenter(
  center: (Offset.zero & MediaQuery.sizeOf(context)).center,
  width: 2,
  height: 2,
);
