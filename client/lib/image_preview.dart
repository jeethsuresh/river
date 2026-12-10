import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'gravitas_navigation.dart';

class ImagePreview extends StatefulWidget {
  const ImagePreview({
    super.key,
    required this.image,
    required this.label,
    this.height,
    this.thumbnail,
    this.errorMessage = 'Unable to display this image.',
  });

  final ImageProvider image;
  final String label;
  final double? height;
  final Widget? thumbnail;
  final String errorMessage;

  @override
  State<ImagePreview> createState() => _ImagePreviewState();
}

class _ImagePreviewState extends State<ImagePreview> {
  RawDialogRoute<void>? _preview;
  Object _imageVisit = Object();

  @override
  void didUpdateWidget(ImagePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image != widget.image) {
      _imageVisit = Object();
      _removePreview();
    }
  }

  @override
  void dispose() {
    _removePreview();
    super.dispose();
  }

  void _removePreview() {
    final preview = _preview;
    _preview = null;
    if (preview == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (preview.isActive) preview.navigator?.removeRoute(preview);
    });
  }

  HistoryDestination _destination() {
    final source = WeakReference(this);
    final visit = _imageVisit;
    return HistoryDestination(() {
      final state = source.target;
      if (state != null && state.mounted && state._imageVisit == visit) {
        state._open();
      }
    });
  }

  void _open() {
    if (_preview?.isActive == true) return;
    final image = widget.image;
    final label = widget.label;
    final preview = RawDialogRoute<void>(
      barrierColor: const Color(0xd9000000),
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      settings: RouteSettings(arguments: _destination()),
      pageBuilder: (context, _, _) => Semantics(
        scopesRoute: true,
        namesRoute: true,
        explicitChildNodes: true,
        label: 'Image preview',
        child: SafeArea(
          child: Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final pixelRatio = MediaQuery.devicePixelRatioOf(context);
                      return FittedBox(
                        fit: BoxFit.contain,
                        child: Image(
                          image: ResizeImage(
                            image,
                            width: math.max(
                              1,
                              (constraints.maxWidth * pixelRatio).ceil(),
                            ),
                            height: math.max(
                              1,
                              (constraints.maxHeight * pixelRatio).ceil(),
                            ),
                            policy: ResizeImagePolicy.fit,
                          ),
                          semanticLabel: label,
                          errorBuilder: (context, _, _) => SizedBox.fromSize(
                            size: constraints.biggest,
                            child: Center(
                              child: Text(
                                'Unable to display this image.',
                                style: Theme.of(context).textTheme.bodyMedium
                                    ?.copyWith(color: Colors.white),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
              PositionedDirectional(
                top: 8,
                end: 8,
                child: Material(
                  color: Colors.black54,
                  shape: const CircleBorder(),
                  child: IconButton(
                    autofocus: true,
                    tooltip: 'Close image preview',
                    color: Colors.white,
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    _preview = preview;
    Navigator.of(context, rootNavigator: true).push(preview).whenComplete(() {
      if (_preview == preview) _preview = null;
    });
  }

  Widget _trigger(Widget child) => Semantics(
    button: true,
    child: Tooltip(
      message: 'View fullscreen',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: _open,
          mouseCursor: SystemMouseCursors.zoomIn,
          child: child,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final thumbnail = widget.thumbnail;
    if (thumbnail != null) return _trigger(thumbnail);
    return Image(
      image: ResizeImage(widget.image, width: 1000),
      height: widget.height,
      fit: BoxFit.contain,
      semanticLabel: widget.label,
      frameBuilder: (_, child, frame, _) =>
          frame == null ? child : _trigger(child),
      errorBuilder: (_, _, _) => Text(widget.errorMessage),
    );
  }
}
