import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import 'retrec_hidden_layers.dart';
import 'retrec_root.dart';

/// Whether [layer] is an [AnnotatedRegionLayer] that composites [child] elsewhere. Stock annotations leave children
/// in place for every value type. A subclass must report its placement through [ContainerLayer.applyTransform].
/// A non-identity transform makes the scene unsupported.
bool isTransformingAnnotation(ContainerLayer layer, Layer child) {
  if (layer is! AnnotatedRegionLayer) return false;
  final probe = (_annotationProbe ?? Matrix4.identity())..setIdentity();
  _annotationProbe = null;
  try {
    layer.applyTransform(child, probe);
    return !probe.isIdentity();
  } finally {
    _annotationProbe = probe;
  }
}

// The slot stays empty during applyTransform so a reentrant call cannot reset the outer call's matrix.
Matrix4? _annotationProbe = Matrix4.identity();

/// The own layers of repaint boundaries whose placement is known from their public fields.
const _boundaryLayers = <Type>{OffsetLayer, OpacityLayer, TransformLayer, ImageFilterLayer};

/// Where a layer's area lands on the image: a [rect] that covers it, in the root's coordinates, and how much the path
/// to it enlarges what is inside, at least 1. [Rect.largest] if a filter, a projection, a layer that the masker cannot
/// replay or an own layer of unknown type can put it anywhere.
typedef RetrecPlacedArea = ({Rect rect, double scale});

/// Places [rect], in the coordinates in which the children of [layer] paint (for a layer that is no [OffsetLayer], its
/// parent's), below the root's own layer [root]. Null if nothing of it reaches the image: it is clipped away, below one
/// of [masks] or a hidden unlinked follower, or detached.
RetrecPlacedArea? placeInRoot(Layer layer, OffsetLayer root, Rect rect, {Map<Layer, Rect> masks = const {}}) {
  final isOpaque = layer is OffsetLayer && !_boundaryLayers.contains(layer.runtimeType);
  if (rect.isEmpty && !isOpaque) return null;
  final path = <Layer>[layer];
  while (!identical(path.last, root)) {
    final parent = path.last.parent;
    if (parent == null || masks.containsKey(parent)) return null;
    if (parent is FollowerLayer && parent.link.leader == null && !(parent.showWhenUnlinked ?? false)) return null;
    path.add(parent);
  }
  final transform = Matrix4.identity();
  Rect? clips;
  var isUnbounded = isOpaque || layer is ImageFilterLayer;
  for (var i = path.length - 2; i > 0; i--) {
    final parent = path[i] as ContainerLayer;
    final child = path[i - 1];
    if (!isReplayedContainer(parent) || isTransformingAnnotation(parent, child)) {
      return (rect: Rect.largest, scale: 1);
    }
    if (parent is TransformLayer) {
      _applyTransformLayer(parent, transform);
      continue;
    }
    if (parent is ImageFilterLayer) isUnbounded = true;
    final clip = _clipBounds(parent);
    if (clip != null) {
      if (_isProjective(transform)) isUnbounded = true;
      final inRoot = MatrixUtils.transformRect(transform, clip);
      clips = clips?.intersect(inRoot) ?? inRoot;
    }
    parent.applyTransform(child, transform);
  }
  if (layer is TransformLayer) {
    _applyTransformLayer(layer, transform);
  } else if (layer is OffsetLayer) {
    transform.translateByDouble(layer.offset.dx, layer.offset.dy, 0, 1);
  }
  // How far a distance of 1 to every side reaches along each axis of the root, also when it is turned and stretched.
  final m = transform.storage;
  final scale = math.max<double>(1, math.max(m[0].abs() + m[4].abs(), m[1].abs() + m[5].abs()));
  if (isUnbounded || _isProjective(transform)) return (rect: Rect.largest, scale: scale);
  final bounds = MatrixUtils.transformRect(transform, rect);
  final visible = clips == null ? bounds : bounds.intersect(clips);
  if (!visible.isFinite) return (rect: Rect.largest, scale: scale);
  return visible.isEmpty ? null : (rect: visible, scale: scale);
}

/// [TransformLayer.applyTransform] can still use the matrix cached by the previous addToScene, so the current offset
/// and matrix are read, as in the masker.
void _applyTransformLayer(TransformLayer layer, Matrix4 transform) {
  final matrix = layer.transform;
  if (matrix == null) throw StateError('TransformLayer without transform');
  transform
    ..translateByDouble(layer.offset.dx, layer.offset.dy, 0, 1)
    ..multiply(matrix);
}

bool _isProjective(Matrix4 transform) {
  final m = transform.storage;
  return m[3] != 0 || m[7] != 0 || m[15] != 1;
}

/// The bounds of a clip layer's clip. A clip layer without a clip is left out, which only widens the result.
Rect? _clipBounds(Layer layer) => switch (layer) {
  ClipRectLayer(:final clipRect) => clipRect,
  ClipRRectLayer(:final clipRRect) => clipRRect?.outerRect,
  ClipRSuperellipseLayer(:final clipRSuperellipse) => clipRSuperellipse?.outerRect,
  ClipPathLayer(:final clipPath) => clipPath?.getBounds(),
  _ => null,
};

/// The layers of the conditional hides that are black on this capture: those that a mask reaches, or another black one,
/// which can show a copy itself. Masks inside a hide count too. A mask below a filter or projection may be drawn
/// anywhere, so it reaches all of them. So does any mask a hide whose own area is not known. A hide that holds a layer
/// the masker cannot replay is always black.
Set<Layer> resolveBlackConditionals(RenderRetrecRoot root, RetrecHiddenLayers hidden) {
  final black = Set<Layer>.identity();
  final conditionals = hidden.conditionals;
  final rootLayer = root.captureLayer;
  if (conditionals == null || rootLayer == null || hidden.masks.containsKey(rootLayer)) return black;
  final sources = <Rect>[
    for (final MapEntry(key: layer, value: rect) in hidden.masks.entries)
      ?placeInRoot(layer, rootLayer, rect, masks: hidden.masks)?.rect,
  ];
  final open = <(ContainerLayer, Rect, Rect)>[];
  for (final MapEntry(key: layer, value: hide) in conditionals.entries) {
    // A subclass can composite the hide in a layer of another type, whose placement is unknown.
    final isReplayed = layer.runtimeType == OffsetLayer && isReplayable(layer, hidden.masks);
    final area = placeInRoot(layer, rootLayer, hide.maskRect, masks: hidden.masks);
    if (!isReplayed) {
      black.add(layer);
      if (area != null) sources.add(area.rect);
    } else if (area != null) {
      // An effect inside reads its surroundings in the hide's own coordinates.
      final radius = hide.conditionalRadius! * area.scale;
      open.add((layer, area.rect, radius.isNaN ? Rect.largest : area.rect.inflate(math.max(0, radius))));
    }
  }
  for (var i = 0; i < sources.length && open.isNotEmpty; i++) {
    open.removeWhere((conditional) {
      final (layer, rect, reach) = conditional;
      if (!reach.overlaps(sources[i])) return false;
      black.add(layer);
      sources.add(rect);
      return true;
    });
  }
  return black;
}
