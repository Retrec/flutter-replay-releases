import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' show Element, RenderObjectElement;

import 'retrec_hidden_layers.dart';
import 'retrec_hide.dart';
import 'retrec_layer_geometry.dart';
import 'retrec_root.dart';

/// Keeps a video that turned private out of an image built before.
///
/// Everything else on an image is fixed when its scene is built, inside the frame it shows. A live texture is not: the
/// engine draws the image later, on the raster thread, and uses the texture's newest content then. So private content
/// that the app shows in the build that hides the texture can reach the image of an earlier frame, which has no mask
/// there. A hide that turned on over a texture of that image while the image is pending therefore drops it.
///
/// Turned on also means added, grown, painted again after it was offstage, or shown in an `OverlayPortal` that opened. Only a hide that contains the texture or
/// overlaps it counts. Others, such as a hidden row that scrolls into view,
/// say nothing about the texture. A texture that moves into a hide that was on already, or into an `OverlayPortal` below
/// one, turned private too.
final class RetrecLiveTextureGuard {
  /// [textureIds] are the live textures on the image, [hidden] its masks, and [revision] the [hideMaskRevision] read
  /// before the image was built from [root].
  RetrecLiveTextureGuard(this._textureIds, RetrecHiddenLayers hidden, this._revision, RenderRetrecRoot root)
    : _wide = Set.of(hidden.wide),
      _painted = Set.identity()..addAll(attachedCaptureHides.where(_isPainted)) {
    _addHidden(_held);
    final rootLayer = root.captureLayer;
    if (rootLayer != null) _addTextures(rootLayer, rootLayer, _textures);
  }

  final Set<int> _textureIds;
  final Set<Layer> _wide;

  /// The hides painted in the last checked frame, at first the one of the image.
  final Set<RenderRetrecHide> _painted;

  /// What the hides held when the image was built. A texture of the image that is among it is public beside it. Its
  /// portals include those that opened since and were checked.
  final _Held _held = _Held();

  /// Where each texture was on the image.
  final Map<int, List<Rect>> _textures = {};
  int _revision;
  bool _isExposed = false;

  /// Whether private content may be on the image. Stays set when the hide is gone again.
  bool get isExposed => _isExposed;

  /// Called in each frame produced while the image is pending and after each wait. Walks what the hides contain, and
  /// the layers only if a hide turned on.
  void check(RenderRetrecRoot root) {
    final since = _revision;
    if (_isExposed) return;
    _painted.retainWhere(_isPainted);
    final isShownAgain = attachedCaptureHides.any((hide) => _isPainted(hide) && !_painted.contains(hide));
    // Stays set if a walk throws.
    _isExposed = true;
    final held = _Held();
    _addHidden(held);
    if (held.textureIds.any((id) => _textureIds.contains(id) && !_held.textureIds.contains(id))) return;
    if (held.views.any((view) => !_held.views.contains(view) && !_isTextureKnown(view))) return;
    // A portal of a hide that was on opened. What it shows can cover a texture like a new hide.
    final isPortalOpened = held.portals.any((portal) => !_held.portals.contains(portal));
    if (since == hideMaskRevision && !isShownAgain && !isPortalOpened) {
      _isExposed = false;
      return;
    }
    _revision = hideMaskRevision;
    _isExposed = _isAnyCovered(root, since);
    _painted.addAll(attachedCaptureHides.where(_isPainted));
    _held.portals.addAll(held.portals);
  }

  static bool _isPainted(RenderRetrecHide hide) => hide.masksCapture && hide.captureLayer?.attached == true;

  bool _isAnyCovered(RenderRetrecRoot root, int since) {
    final rootLayer = root.captureLayer;
    if (rootLayer == null || !rootLayer.attached) return true;
    final masks = <Layer, Rect>{};
    for (final hide in attachedCaptureHides) {
      if (!hide.masksCapture) continue;
      final isPainted = _isPainted(hide);
      final isShownAgain = isPainted && !_painted.contains(hide);
      if (hide.hiddenSinceRevision <= since && !isShownAgain) continue;
      // It may hold the texture without painting it.
      final held = _Held();
      _addHeldBy(hide, held);
      if (held.textureIds.any(_textureIds.contains) || !held.views.every(_isTextureKnown)) return true;
      if (isPainted) masks[hide.captureLayer!] = hide.captureMaskRect;
    }
    // What a hide shows elsewhere (an `OverlayPortal`) is masked at another boundary.
    final hidden = collectHiddenLayers(root);
    // The whole page is hidden, which it was not on the image.
    if (hidden.masks.containsKey(rootLayer)) return true;
    for (final layer in hidden.wide) {
      if (!_wide.contains(layer)) masks[layer] = hidden.masks[layer]!;
    }
    if (masks.isEmpty) return false;
    final areas = <Rect>[
      for (final MapEntry(key: layer, value: rect) in masks.entries) ?placeInRoot(layer, rootLayer, rect)?.rect,
    ];
    final current = <int, List<Rect>>{};
    if (_addTextures(rootLayer, rootLayer, current, masks: masks)) return true;
    return _textureIds.any((id) {
      // A texture that the hiding build took away counts where the image shows it.
      final places = current[id] ?? _textures[id] ?? const [];
      return places.any((place) => areas.any(place.overlaps));
    });
  }

  /// Adds where the textures of the image are below [layer] to [places]. Returns whether one of [masks] holds one.
  bool _addTextures(Layer layer, OffsetLayer root, Map<int, List<Rect>> places, {Map<Layer, Rect> masks = const {}}) {
    if (layer is TextureLayer) {
      if (!_textureIds.contains(layer.textureId)) return false;
      for (Layer? parent = layer.parent; parent != null; parent = parent.parent) {
        if (masks.containsKey(parent)) return true;
      }
      final place = placeInRoot(layer, root, layer.rect)?.rect;
      if (place != null) (places[layer.textureId] ??= []).add(place);
      return false;
    }
    if (layer is! ContainerLayer) return false;
    for (Layer? child = layer.firstChild; child != null; child = child.nextSibling) {
      if (_addTextures(child, root, places, masks: masks)) return true;
    }
    return false;
  }

  /// Adds what the hides that are on hold to [held].
  static void _addHidden(_Held held) {
    for (final hide in attachedCaptureHides) {
      if (hide.masksCapture) _addHeldBy(hide, held);
    }
  }

  /// Adds what is below [hide] to [held], also in an `OverlayPortal`: the hide's element built its content, but the
  /// Overlay is the render parent.
  static void _addHeldBy(RenderRetrecHide hide, _Held held) {
    _addBelow(hide, held);
    void visit(Element element, RenderObject parent) {
      var nearest = parent;
      if (element is RenderObjectElement) {
        nearest = element.renderObject;
        if (nearest is RenderRetrecHide && nearest.masksCapture) return;
        if (!identical(nearest.parent, parent) && held.portals.add(nearest)) _addBelow(nearest, held);
      }
      element.visitChildren((child) => visit(child, nearest));
    }

    captureHideElement(hide)?.visitChildren((child) => visit(child, hide));
  }

  /// Adds the textures and native views below [object], painted or not, to [held], without those of hides inside it
  /// that are on: they are not on the image, or their own hide is checked.
  static void _addBelow(RenderObject object, _Held held) {
    if (object is TextureBox) {
      held.textureIds.add(object.textureId);
    } else if (object is PlatformViewRenderBox) {
      held.views.add(object);
      final layer = _layerOf(object);
      if (layer != null) _addDrawn(layer, held.textureIds);
    } else {
      object.visitChildren((child) {
        if (child is! RenderRetrecHide || !child.masksCapture) _addBelow(child, held);
      });
    }
  }

  static Layer? _layerOf(PlatformViewRenderBox view) {
    // ignore: invalid_use_of_protected_member
    final layer = view.layer;
    return layer != null && layer.attached ? layer : null;
  }

  /// Whether the texture of [view], if it has one, can be read. Not while the view is unpainted.
  static bool _isTextureKnown(PlatformViewRenderBox view) {
    final layer = _layerOf(view);
    return layer != null && _addDrawn(layer, {});
  }

  /// Adds the textures that a platform view drew below [layer] to [ids]. Returns whether it drew anything.
  static bool _addDrawn(Layer layer, Set<int> ids) {
    if (layer is TextureLayer) ids.add(layer.textureId);
    if (layer is! ContainerLayer) return layer is TextureLayer || layer is PlatformViewLayer;
    var isDrawn = false;
    for (Layer? child = layer.firstChild; child != null; child = child.nextSibling) {
      isDrawn = _addDrawn(child, ids) || isDrawn;
    }
    return isDrawn;
  }
}

/// What hides that are on contain.
final class _Held {
  final Set<int> textureIds = {};
  final Set<PlatformViewRenderBox> views = Set.identity();

  /// What they show in an `OverlayPortal`: the outermost render object of each.
  final Set<RenderObject> portals = Set.identity();
}
