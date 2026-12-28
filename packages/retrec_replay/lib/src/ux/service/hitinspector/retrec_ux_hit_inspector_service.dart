import 'dart:ui' show PointerDeviceKind;

import 'package:cupertino_ui/cupertino_ui.dart'
    as cupertino_ui
    show CupertinoButton, CupertinoDialogAction, CupertinoListTile, CupertinoPageScaffold;
import 'package:flutter/gestures.dart'
    show
        DoubleTapGestureRecognizer,
        GestureRecognizer,
        HitTestTarget,
        HorizontalDragGestureRecognizer,
        LongPressGestureRecognizer,
        PanGestureRecognizer,
        ScaleGestureRecognizer,
        TapGestureRecognizer,
        VerticalDragGestureRecognizer;
// Legacy compatibility: apps that still use the Material and Cupertino libraries bundled with Flutter.
// ignore: deprecated_member_use
import 'package:flutter/cupertino.dart'
    as flutter_cupertino
    show CupertinoButton, CupertinoDialogAction, CupertinoListTile, CupertinoPageScaffold;
// ignore: deprecated_member_use
import 'package:flutter/material.dart'
    as flutter_material
    show DropdownButton, DropdownMenu, DropdownMenuItem, NavigationDrawerDestination, Scaffold;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart'
    as material_ui
    show DropdownButton, DropdownMenu, DropdownMenuItem, NavigationDrawerDestination, Scaffold;

import '../../../core/uitree/retrec_overlay_theater_utils.dart';
import '../../retrec_ignore_ux_issues.dart';
import '../../retrec_ux_issue.dart';
import '../../retrec_ux_tap_detector.dart';
import 'retrec_ux_portal_content.dart';

/// Internal service inspecting hit-test paths, gesture detectors, portal owners, and disabled-semantics fallbacks.
final class RetrecUxHitInspectorService {
  const RetrecUxHitInspectorService({required this.maxTreeNodes});

  final int maxTreeNodes;

  /// Inspects hit-test paths at [globalPosition], skipping entries already inspected on an accepted path.
  /// Returns `null` if [globalPosition] lies outside the attached `RetrecRoot` bounds, an ancestor hides the root, or
  /// an Overlay above the root does not draw it or gives the press to something drawn above it.
  /// Whatever [dispatchedHits], Flutter's hit test of the same press, did not reach does not count: a moving list takes
  /// the press itself to stop and only then lets presses through to its rows.
  RetrecUxTapInspection? inspectTapAt({
    required Offset globalPosition,
    required PointerDeviceKind deviceKind,
    required Element? rootElement,
    required RenderBox? rootRenderBox,
    required int visualRevision,
    required int screenRevision,
    required bool isRageTapIgnoredByScreen,
    HitTestResult? dispatchedHits,
  }) {
    if (rootRenderBox == null || rootElement == null || !rootRenderBox.attached || !rootRenderBox.hasSize) return null;
    final local = RetrecOverlayTheaterUtils.tryGlobalToLocal(rootRenderBox, globalPosition);
    if (local == null || !rootRenderBox.paintBounds.contains(local)) return null;
    // Hit testing starts at the root, so it would also reach a root whose page is covered or below a dialog.
    if (RetrecOverlayTheaterUtils.isHiddenAbove(rootRenderBox) ||
        RetrecOverlayTheaterUtils.isCoveredAbove(rootElement, rootRenderBox, at: globalPosition)) {
      return null;
    }

    final result = BoxHitTestResult();
    rootRenderBox.hitTest(result, position: local);
    final dispatched = dispatchedHits == null
        ? null
        : (Set<HitTestTarget>.identity()..addAll(dispatchedHits.path.map((entry) => entry.target)));
    var isAnyWithheld = false;

    var isInteractive = false;
    var hasSemanticsOnTap = false;
    var hasGestureOnTap = false;
    var isInert = false;
    var isDisabled = false;
    var hasPointerListenerOnPath = false;
    RenderObject? topHitTarget;
    final inherited = rootPolicy(rootElement).ignored;
    Set<RetrecUxIssue>? ignored = inherited.isEmpty ? null : inherited;
    final visited = Set<RenderObject>.identity();
    // The disabled controls around an enabled one that takes the press.
    final passedDisabled = Set<RenderObject>.identity();
    Set<RenderObject>? portals;
    // Content an OverlayPortal shows is off the render path of the widgets holding the portal. One lookup per press
    // finds the element showing it, which the hit-path element walks enter and whose ancestors are those widgets. It is
    // created only once an accepted path reaches such content, so a press reaching none allocates nothing for it.
    RetrecUxPortalContent? portalContent;
    // A tappable span comes right before the paragraph or field that shows it.
    var isOnTappableSpan = false;
    var hasTappableSpan = false;

    for (final entry in result.path) {
      final target = entry.target;
      if (dispatched != null && !dispatched.contains(target)) {
        isAnyWithheld = true;
        continue;
      }
      if (target is TextSpan) isOnTappableSpan = _takesTaps(target.recognizer, deviceKind);
      if (target is! RenderObject) continue;
      final showsTappableSpan = isOnTappableSpan;
      isOnTappableSpan = false;
      // An accepted descendant contributed this entire path. A translucent hit can still need
      // an opaque target for the disabled-control fallback, so wait until we have one.
      if (topHitTarget != null && visited.contains(target)) continue;
      if (target is RenderBox && RetrecOverlayTheaterUtils.tryGlobalToLocal(target, globalPosition) == null) continue;
      // Walk from leaf to root for this hit-test entry so we discard all signals (including visited nodes and
      // pointer-listener flags) if any ancestor clipper clips out [globalPosition] or has a singular transform.
      var entryInteractive = false;
      var entrySemanticsOnTap = false;
      var entryGestureOnTap = false;
      // Whether an enabled control takes the press below a disabled one, such as the delete icon of an InputChip.
      var isTapTaken = false;
      var entryDisabled = false;
      var entryHasPointerListener = false;
      var entryClipped = false;
      Set<RetrecUxIssue>? entryIgnored;
      List<RenderObject>? entryPortals;
      List<RenderObject>? entryPassedDisabled;
      final entryNodes = <RenderObject>[];
      RenderObject? current = target;
      RenderObject? previous;
      while (current != null) {
        entryNodes.add(current);
        if (RetrecOverlayTheaterUtils.isClippedOut(current, previous, globalPosition) ||
            RetrecOverlayTheaterUtils.hidesSubtree(current)) {
          entryClipped = true;
          break;
        }
        if (current is RenderRetrecIgnoreUxIssues && current.enabled && current.issues.isNotEmpty) {
          entryIgnored ??= <RetrecUxIssue>{};
          entryIgnored.addAll(current.issues);
        }
        if (current is RenderSemanticsAnnotations) {
          final props = current.properties;
          if (props.enabled == false) {
            if (isTapTaken) {
              (entryPassedDisabled ??= <RenderObject>[]).add(current);
            } else if (!passedDisabled.contains(current) &&
                RetrecOverlayTheaterUtils.tryGlobalToLocal(current, globalPosition) != null &&
                RetrecOverlayTheaterUtils.hasVisibleDescendantRenderObject(current)) {
              entryDisabled = true;
            }
          } else {
            if (props.onTap != null) {
              entrySemanticsOnTap = true;
              entryInteractive = true;
              isTapTaken = true;
            } else if (props.button == true ||
                props.textField == true ||
                props.toggled != null ||
                props.checked != null ||
                // Also `false`, as on a ListTile or Chip without a callback: it looks tappable.
                props.selected != null) {
              entryInteractive = true;
            }
          }
        } else if (current is RenderSemanticsGestureHandler) {
          if (current.onTap != null) {
            entryGestureOnTap = true;
            isTapTaken = true;
          }
        } else if (current is RenderPointerListener && !identical(current, rootRenderBox)) {
          entryHasPointerListener = true;
        }
        if (identical(current, rootRenderBox)) break;
        if (RetrecOverlayTheaterUtils.isAdoptedOutsideChildList(current)) {
          (entryPortals ??= <RenderObject>[]).add(current);
        }
        previous = current;
        current = current.parent;
      }
      if (!entryClipped && entryPortals != null) {
        portalContent ??= RetrecUxPortalContent(maxTreeNodes: maxTreeNodes);
      }
      if (!entryClipped && (entryDisabled || entryInteractive || entryHasPointerListener || showsTappableSpan)) {
        final entrySet = Set<RenderObject>.identity()..addAll(entryNodes);
        if (_hasHiddenVisibilityOnPath(rootElement, entrySet, entryPortals, portalContent)) {
          entryClipped = true;
        }
      }
      if (!entryClipped) {
        final isPaintlessTranslucent =
            target is RenderPointerListener ||
            (target is RenderProxyBoxWithHitTestBehavior && target.behavior == HitTestBehavior.translucent);
        if (!isPaintlessTranslucent) {
          topHitTarget ??= target;
        }
        visited.addAll(entryNodes);
        if (entryPassedDisabled != null) passedDisabled.addAll(entryPassedDisabled);
        if (entryHasPointerListener) hasPointerListenerOnPath = true;
        if (entryDisabled) isDisabled = true;
        if (entryInteractive) isInteractive = true;
        if (showsTappableSpan) hasTappableSpan = true;
        if (entrySemanticsOnTap) hasSemanticsOnTap = true;
        if (entryGestureOnTap) hasGestureOnTap = true;
        if (entryIgnored != null) {
          ignored ??= <RetrecUxIssue>{};
          ignored.addAll(entryIgnored);
        }
        if (entryPortals != null) (portals ??= Set<RenderObject>.identity()).addAll(entryPortals);
      }
    }

    // A DropdownButton showing its hint has only the listener of its detector on the path.
    if (!isDisabled && (isInteractive || hasPointerListenerOnPath)) {
      isDisabled = _isInDisabledControl(rootElement, visited, deviceKind, portals, portalContent);
    }
    if (!isDisabled && hasPointerListenerOnPath) {
      final detectorMatch = _inspectGestureDetectorsOnPath(rootElement, visited, deviceKind, portals, portalContent);
      if (detectorMatch == _GestureDetectorMatch.accepted) {
        isInteractive = true;
      } else if (detectorMatch == _GestureDetectorMatch.rejectedDevice && !hasSemanticsOnTap) {
        isInteractive = false;
      } else if (detectorMatch == _GestureDetectorMatch.none && !hasSemanticsOnTap && !hasTappableSpan) {
        final (:isInListTile, :takesTaps) = _inspectInertTarget(rootElement, visited, portals, portalContent);
        if (isInListTile) isInteractive = true;
        isInert = isInteractive && !takesTaps && !hasGestureOnTap;
      }
    }
    // The span has its own recognizer, whatever the detectors around it accept.
    if (hasTappableSpan) isInteractive = true;

    // The fallback would find the disabled rows of a list that withheld the press from them.
    if (!isDisabled && !isInteractive && !isAnyWithheld) {
      final fallbackIgnored = _findDisabledSemanticsAt(rootElement, rootRenderBox, globalPosition, topHitTarget);
      if (fallbackIgnored != null) {
        isDisabled = true;
        if (fallbackIgnored.isNotEmpty) {
          ignored ??= <RetrecUxIssue>{};
          ignored.addAll(fallbackIgnored);
        }
      }
    }

    if (portals != null && portalContent != null && (isInteractive || isDisabled)) {
      final owners = portalContent.ownersIgnored(rootElement, portals, visited, ignored ?? const <RetrecUxIssue>{});
      if (owners.isNotEmpty) (ignored ??= <RetrecUxIssue>{}).addAll(owners);
    }

    return RetrecUxTapInspection(
      isInteractive: isInteractive && !isDisabled,
      isDisabled: isDisabled,
      ignoredIssues: ignored ?? const <RetrecUxIssue>{},
      visualRevision: visualRevision,
      screenRevision: screenRevision,
      isRageTapIgnoredByScreen: isRageTapIgnoredByScreen,
      isInert: isInert && !isDisabled,
    );
  }

  /// Whether the [recognizer] of a `TextSpan` handles primary taps of [deviceKind], as `GestureDetector` would.
  static bool _takesTaps(GestureRecognizer? recognizer, PointerDeviceKind deviceKind) {
    final isTap = switch (recognizer) {
      TapGestureRecognizer(:final onTap, :final onTapUp, :final onTapDown) =>
        onTap != null || onTapUp != null || onTapDown != null,
      DoubleTapGestureRecognizer(:final onDoubleTap) => onDoubleTap != null,
      _ => false,
    };
    return isTap && (recognizer!.supportedDevices?.contains(deviceKind) ?? true);
  }

  /// An OverlayPortal may paint the root outside the render subtree of an enclosing policy.
  static ({bool hidden, Set<RetrecUxIssue> ignored}) rootPolicy(
    Element root, {
    bool Function(RenderObject)? hidesField,
  }) {
    var hidden = false;
    Set<RetrecUxIssue>? ignored;
    root.visitAncestorElements((ancestor) {
      if (ancestor is RenderObjectElement) {
        final node = ancestor.renderObject;
        if (!hidden && hidesField != null && hidesField(node)) hidden = true;
        if (node is RenderRetrecIgnoreUxIssues && node.enabled && node.issues.isNotEmpty) {
          (ignored ??= <RetrecUxIssue>{}).addAll(node.issues);
        }
      }
      return true;
    });
    return (hidden: hidden, ignored: ignored ?? const <RetrecUxIssue>{});
  }

  /// O(depth) element walk pruned to [hitPathRenderObjects] to detect `GestureDetector` primary-tap handlers
  /// (including `excludeFromSemantics: true`) matching [deviceKind], while excluding secondary-tap-only detectors,
  /// unsupported input devices, and framework drag listeners. It enters the portal content in [portals] from the
  /// element [portalContent] finds for it, so the widgets holding the portal, which do not paint it, are skipped.
  ///
  /// A detector whose only tap handler is `onTap` and that holds a whole page or Navigator on the path, or is the body
  /// of a page ([_wrapsWholeBody]) or as large as it ([_coversPage]), does not count: apps close the keyboard that way,
  /// and blank space does not look tappable.
  _GestureDetectorMatch _inspectGestureDetectorsOnPath(
    Element root,
    Set<RenderObject> hitPathRenderObjects,
    PointerDeviceKind deviceKind,
    Set<RenderObject>? portals,
    RetrecUxPortalContent? portalContent,
  ) {
    if (!root.mounted) return _GestureDetectorMatch.none;
    var hasAccepted = false;
    var hasRejectedDevice = false;
    var hasPage = false;
    Widget? pageBody;
    // The box of the innermost page's body, or of a Navigator.
    RenderObject? pageBox;
    // Whether the parent of the element being walked is the page body or only wraps it.
    var isBodyPath = false;
    var visitedCount = 0;

    void walk(Element element) {
      if (hasAccepted || visitedCount >= maxTreeNodes) return;
      final ro = element.renderObject;
      if (ro == null || !hitPathRenderObjects.contains(ro)) return;
      visitedCount++;
      final widget = element.widget;
      if (widget is Offstage && widget.offstage) return;
      if (widget is SliverOffstage && widget.offstage) return;
      if (widget is Visibility && !widget.visible && widget.maintainSize) return;
      if (widget is SliverVisibility && !widget.visible && widget.maintainSize) return;
      if (element is RenderObjectElement && RetrecOverlayTheaterUtils.isZeroOpacity(element.renderObject)) return;
      final isPage = _isPage(widget);
      final outerPageBody = pageBody;
      final outerPageBox = pageBox;
      if (isPage) {
        hasPage = true;
        pageBody = _pageBody(widget);
        pageBox = pageBody == null ? ro : null;
        isBodyPath = false;
      }
      var isPageTapCandidate = false;
      if (widget is GestureDetector) {
        if (_hasPrimaryTap(widget)) {
          if (_accepts(widget, deviceKind)) {
            isPageTapCandidate = widget.onTapUp == null && widget.onTapDown == null && widget.onDoubleTap == null;
            if (!isPageTapCandidate) {
              hasAccepted = true;
              return;
            }
          } else {
            hasRejectedDevice = true;
          }
        }
      }
      final hadPage = hasPage;
      final wasBodyPath = isBodyPath;
      if (identical(widget, pageBody)) pageBox = ro;
      final isInBodyPath = isBodyPath || identical(widget, pageBody);
      final isBody = isInBodyPath && widget is GestureDetector;
      if (isPageTapCandidate) hasPage = false;
      // A constant body can be the same object as a widget elsewhere on the page.
      if (isInBodyPath) pageBody = null;
      isBodyPath = isInBodyPath && !isBody && _wrapsWholeBody(element);
      element.visitChildren(walk);
      isBodyPath = false;
      if (portals != null && portalContent != null && element is RenderObjectElement) {
        portalContent.visit(element, portals, walk);
      }
      isBodyPath = wasBodyPath;
      if (isPage) {
        pageBody = outerPageBody;
        pageBox = outerPageBox;
      }
      if (isPageTapCandidate) {
        final hasContent = widget is GestureDetector && widget.child != null;
        if (!hasPage && !isBody && !(hasContent && _coversPage(ro, pageBox))) hasAccepted = true;
        hasPage = hasPage || hadPage;
      }
    }

    walk(root);
    if (hasAccepted) return _GestureDetectorMatch.accepted;
    if (hasRejectedDevice) return _GestureDetectorMatch.rejectedDevice;
    return _GestureDetectorMatch.none;
  }

  /// O(depth) walk pruned to [hitPathRenderObjects], like the gesture walk, for a press no control or detector answers:
  /// whether it lands in a `CupertinoListTile`, which does not tell the semantics tree what it is, and whether anything
  /// around it may still take taps, such as the `GestureDetector` of a page that closes the keyboard. The `Listener` of
  /// a `RawGestureDetector` only feeds its recognizers, and one around the page watches every press.
  ({bool isInListTile, bool takesTaps}) _inspectInertTarget(
    Element root,
    Set<RenderObject> hitPathRenderObjects,
    Set<RenderObject>? portals,
    RetrecUxPortalContent? portalContent,
  ) {
    var isInListTile = false;
    var hasTapDetector = false;
    var hasListener = false;
    // Whether the next Listener is the one that a RawGestureDetector builds.
    var isDetectorListener = false;
    var visitedCount = 0;

    void walk(Element element) {
      if (visitedCount >= maxTreeNodes) return;
      final ro = element.renderObject;
      if (ro == null || !hitPathRenderObjects.contains(ro)) return;
      visitedCount++;
      final widget = element.widget;
      // A Navigator listens above its Overlay, which holds every page, dialog and sheet.
      if (widget is Overlay || _isPage(widget)) hasListener = false;
      switch (widget) {
        case cupertino_ui.CupertinoListTile() || flutter_cupertino.CupertinoListTile():
          isInListTile = true;
        case GestureDetector():
          if (_hasPrimaryTap(widget)) hasTapDetector = true;
        case RawGestureDetector(:final gestures):
          if (!gestures.keys.every(_nonTapRecognizers.contains)) hasTapDetector = true;
          isDetectorListener = true;
        case Listener(:final onPointerDown, :final onPointerUp):
          if (!isDetectorListener && (onPointerDown != null || onPointerUp != null)) hasListener = true;
          isDetectorListener = false;
        default:
      }
      element.visitChildren(walk);
      if (widget is RawGestureDetector) isDetectorListener = false;
      if (portals != null && portalContent != null && element is RenderObjectElement) {
        portalContent.visit(element, portals, walk);
      }
    }

    if (root.mounted) walk(root);
    // A walk that ran out of budget did not see everything.
    return (isInListTile: isInListTile, takesTaps: hasTapDetector || hasListener || visitedCount >= maxTreeNodes);
  }

  static const Set<Type> _nonTapRecognizers = <Type>{
    HorizontalDragGestureRecognizer,
    LongPressGestureRecognizer,
    PanGestureRecognizer,
    ScaleGestureRecognizer,
    VerticalDragGestureRecognizer,
  };

  /// O(depth) check pruned to [hitPathRenderObjects], like the gesture walk: whether the press lands in a stock control
  /// that is disabled without saying so in its semantics, and in nothing inside it that takes taps of [deviceKind].
  bool _isInDisabledControl(
    Element root,
    Set<RenderObject> hitPathRenderObjects,
    PointerDeviceKind deviceKind,
    Set<RenderObject>? portals,
    RetrecUxPortalContent? portalContent,
  ) {
    if (!root.mounted) return false;
    var isDisabled = false;
    // A closed DropdownButton shows its selected item, also a disabled one, and still opens its menu.
    var isInDropdownButton = false;
    var visitedCount = 0;

    void walk(Element element) {
      if (visitedCount >= maxTreeNodes) return;
      final ro = element.renderObject;
      if (ro == null || !hitPathRenderObjects.contains(ro)) return;
      visitedCount++;
      final widget = element.widget;
      final isEnabled = isInDropdownButton ? null : _isSilentControlEnabled(widget);
      final wasInDropdownButton = isInDropdownButton;
      if (widget is material_ui.DropdownButton || widget is flutter_material.DropdownButton) isInDropdownButton = true;
      if (isEnabled != null) {
        isDisabled = !isEnabled;
      } else if (isDisabled) {
        final takesTap = switch (widget) {
          GestureDetector() => _hasPrimaryTap(widget) && _accepts(widget, deviceKind),
          // A text field has no GestureDetector.
          Semantics(:final properties) => properties.enabled != false && properties.onTap != null,
          _ => false,
        };
        if (takesTap) isDisabled = false;
      }
      element.visitChildren(walk);
      if (portals != null && portalContent != null && element is RenderObjectElement) {
        portalContent.visit(element, portals, walk);
      }
      isInDropdownButton = wasInDropdownButton;
    }

    walk(root);
    return isDisabled;
  }

  static bool _hasPrimaryTap(GestureDetector widget) =>
      widget.onTap != null || widget.onTapUp != null || widget.onTapDown != null || widget.onDoubleTap != null;

  static bool _accepts(GestureDetector widget, PointerDeviceKind deviceKind) =>
      widget.supportedDevices?.contains(deviceKind) ?? true;

  /// Whether a stock control that sets no `Semantics(enabled: false)` while disabled is enabled; `null` for any other
  /// widget. A `DropdownButtonFormField` builds a `DropdownButton`.
  static bool? _isSilentControlEnabled(Widget widget) => switch (widget) {
    cupertino_ui.CupertinoButton(:final enabled) || flutter_cupertino.CupertinoButton(:final enabled) => enabled,
    cupertino_ui.CupertinoDialogAction(:final onPressed) ||
    flutter_cupertino.CupertinoDialogAction(:final onPressed) => onPressed != null,
    material_ui.DropdownMenu(:final enabled) || flutter_material.DropdownMenu(:final enabled) => enabled,
    material_ui.DropdownMenuItem(:final enabled) || flutter_material.DropdownMenuItem(:final enabled) => enabled,
    material_ui.NavigationDrawerDestination(:final enabled) ||
    flutter_material.NavigationDrawerDestination(:final enabled) => enabled,
    material_ui.DropdownButton(:final items) => (items?.isNotEmpty ?? false) && _hasOnChanged(widget),
    flutter_material.DropdownButton(:final items) => (items?.isNotEmpty ?? false) && _hasOnChanged(widget),
    _ => null,
  };

  /// Read dynamically: `onChanged` of a `DropdownButton<int>` read as one of a `DropdownButton<dynamic>` throws.
  static bool _hasOnChanged(dynamic dropdownButton) => dropdownButton.onChanged != null;

  static bool _isPage(Widget widget) =>
      widget is Navigator ||
      widget is material_ui.Scaffold ||
      widget is flutter_material.Scaffold ||
      widget is cupertino_ui.CupertinoPageScaffold ||
      widget is flutter_cupertino.CupertinoPageScaffold;

  static Widget? _pageBody(Widget page) => switch (page) {
    material_ui.Scaffold(:final body) || flutter_material.Scaffold(:final body) => body,
    cupertino_ui.CupertinoPageScaffold(:final child) || flutter_cupertino.CupertinoPageScaffold(:final child) => child,
    _ => null,
  };

  /// Whether the child of [element], which is or wraps the body of a page, is still the whole body: [element] draws
  /// nothing itself (such as a `StatelessWidget`, `Builder` or `Form`) or only adds space or a color. The child of a
  /// `Center` or `Column`, or of a box or decoration with a size of its own, can be a card.
  static bool _wrapsWholeBody(Element element) =>
      element is ComponentElement ||
      switch (element.widget) {
        Padding() || ColoredBox() || Semantics() || LayoutBuilder() => true,
        SizedBox() || ConstrainedBox() || DecoratedBox() => _fillsParent(element.renderObject),
        _ => false,
      };

  /// Whether [box] is at least as large as [page], the body of a page that fills its place, whatever is between them: a
  /// `RetrecHide`, a tab view, a `Stack` or a scroll view, for example.
  static bool _coversPage(RenderObject box, RenderObject? page) =>
      box is RenderBox &&
      page is RenderBox &&
      box.hasSize &&
      _fillsParent(page) &&
      box.size.width >= page.size.width &&
      box.size.height >= page.size.height;

  static bool _fillsParent(RenderObject? box) => box is RenderBox && box.hasSize && box.size == box.constraints.biggest;

  /// O(depth) check pruned to [hitPathRenderObjects] to reject controls inside `Visibility.maintain(visible: false)`
  /// or `SliverVisibility(visible: false, maintainSize: true)` (which remain hit-testable while suppressing paint).
  /// Like the gesture walk, it enters the portal content in [portals] from the element [portalContent] finds for it:
  /// such a widget around the portal leaves that content painted, one inside the content hides it.
  bool _hasHiddenVisibilityOnPath(
    Element root,
    Set<RenderObject> hitPathRenderObjects,
    List<RenderObject>? portals,
    RetrecUxPortalContent? portalContent,
  ) {
    if (!root.mounted) return false;
    var hidden = false;
    var visitedCount = 0;

    void walk(Element element) {
      if (hidden || visitedCount >= maxTreeNodes) return;
      final ro = element.renderObject;
      if (ro == null || !hitPathRenderObjects.contains(ro)) return;
      visitedCount++;
      final widget = element.widget;
      if ((widget is Visibility && !widget.visible && widget.maintainSize) ||
          (widget is SliverVisibility && !widget.visible && widget.maintainSize)) {
        hidden = true;
        return;
      }
      element.visitChildren(walk);
      if (portals != null && portalContent != null && element is RenderObjectElement) {
        portalContent.visit(element, portals, walk);
      }
    }

    walk(root);
    return hidden;
  }

  /// Transform-, clip-, visibility-, and occlusion-aware fallback for disabled controls wrapped in `IgnorePointer`
  /// (which opt out of hit-testing). Standard Material/Cupertino disabled buttons participate in hit-testing directly
  /// and do not require this fallback. Like the sampler, it skips Overlay entries that an opaque entry covers: a press
  /// that hits nothing drawn above them would otherwise reach their controls. Only a portal in such an entry that
  /// targets the root Overlay paints, in that Overlay, so the entries a nested Overlay covers are walked after every
  /// other branch, top-most first, and only while the root Overlay draws portal content. A control found there counts
  /// only off the covering theaters.
  ///
  /// Like the sampler, it walks below a transparent or offstage owner or a hidden unlinked follower only after every
  /// branch painted in place, within the same budget. A portal there paints above the in-place content, so a disabled
  /// control it shows is found first while the budget lasts. Once a branch was deferred, an in-place match counts only
  /// if the walk reached [topHitTarget] in place: otherwise the target may be in a portal drawn above the match that
  /// the walk missed because the budget ended or a clip around the portal's owner, which does not clip the portal,
  /// pruned it.
  ///
  /// Documented heuristic boundary (Flutter exposes no public compositor/paint-order or non-convex clip query):
  /// custom `FlowDelegate.paintChildren` reordering, opaque overlays wrapped in `IgnorePointer` or `AbsorbPointer`,
  /// `RenderStack`'s private `_hasVisualOverflow`, `Semantics(enabled: false)` placed *outside* a clip or
  /// `Visibility.maintain(visible: false)`, and non-convex `ClipPath` holes are best-effort approximations.
  Set<RetrecUxIssue>? _findDisabledSemanticsAt(
    Element root,
    RenderBox? rootRenderBox,
    Offset globalPosition,
    RenderObject? topHitTarget,
  ) {
    if (!root.mounted) return null;
    var visited = 0;
    var occluded = false;
    var isTopReached = false;
    Set<RetrecUxIssue>? matchedIgnored;
    // Children of nodes that paint nothing in place, top-most first, with the arguments the walk would have passed
    // them, and the entries nested Overlays cover, walked after them.
    final deferred = <_FallbackBranch>[];
    final coveredBranches = <_FallbackBranch>[];
    late final theaterAboveRoot = RetrecOverlayTheaterUtils.outermostTheaterAbove(root);

    bool walk(
      Element element,
      Set<RetrecUxIssue> inheritedIgnored, {
      bool isTheater = false,
      RenderObject? outer,
      List<RenderObject> covers = const <RenderObject>[],
    }) {
      if (occluded || visited >= maxTreeNodes) return false;
      visited++;
      final widget = element.widget;
      // An offstage owner is not pruned: like a transparent one, it is deferred below by its render object.
      if (widget is Visibility && !widget.visible && widget.maintainSize) return false;
      if (widget is SliverVisibility && !widget.visible && widget.maintainSize) return false;

      var ignored = inheritedIgnored;
      if (widget is RetrecIgnoreUxIssues) {
        final issues = mountedIgnoredUxIssues(element);
        if (issues.isNotEmpty) ignored = <RetrecUxIssue>{...inheritedIgnored, ...issues};
      }

      RenderObject? ownRenderObject;
      if (element is RenderObjectElement) {
        ownRenderObject = element.renderObject;
        if (identical(ownRenderObject, topHitTarget)) isTopReached = true;
        final renderChild = ownRenderObject is RenderObjectWithChildMixin ? ownRenderObject.child : null;
        if (RetrecOverlayTheaterUtils.isClippedOut(ownRenderObject, renderChild, globalPosition)) return false;
        if (ownRenderObject is RenderSemanticsAnnotations && ownRenderObject.properties.enabled == false) {
          final local = RetrecOverlayTheaterUtils.tryGlobalToLocal(ownRenderObject, globalPosition);
          // The element walk only finds candidates; it enters transparent and offstage owners and hidden unlinked
          // followers, whose portals may paint elsewhere, and covered entries. Whether the control is painted is
          // decided on its render path.
          if (local != null &&
              ownRenderObject.paintBounds.contains(local) &&
              !RetrecOverlayTheaterUtils.isHiddenOnRenderPath(ownRenderObject, rootRenderBox) &&
              !RetrecOverlayTheaterUtils.paintsThrough(ownRenderObject, covers, rootRenderBox) &&
              RetrecOverlayTheaterUtils.hasVisibleDescendantElement(element)) {
            matchedIgnored = ignored;
            return true;
          }
        }
      }

      var found = false;
      final ro = element is MultiChildRenderObjectElement ? element.renderObject : null;
      final isIndexedStack = ro is RenderIndexedStack;
      final selectedStackIndex = isIndexedStack ? ro.index : null;
      final drawnEntries = isTheater ? RetrecOverlayTheaterUtils.onstageEntries(element) : null;
      final children = <Element>[];
      final coveredEntries = isTheater ? <Element>[] : null;
      var childIndex = 0;
      element.visitChildren((Element child) {
        if (!isIndexedStack || childIndex == selectedStackIndex) {
          if (drawnEntries?.contains(child) ?? true) {
            children.add(child);
          } else {
            coveredEntries?.add(child);
          }
        }
        childIndex++;
      });
      final isOverlay = widget is Overlay;
      final childOuter = isTheater ? outer ?? ownRenderObject : outer;
      if (coveredEntries != null && coveredEntries.isNotEmpty) {
        final entryCovers = RetrecOverlayTheaterUtils.coversFor(element, theaterAboveRoot ?? outer, covers);
        if (entryCovers != null) {
          for (final entry in coveredEntries.reversed) {
            coveredBranches.add((element: entry, ignored: ignored, outer: childOuter, covers: entryCovers));
          }
        }
      }
      // A transparent or offstage owner or a hidden unlinked follower paints nothing in place, so a large subtree below
      // it must not use up the budget before a visible control painted below it is reached.
      final defersChildren = ownRenderObject != null && RetrecOverlayTheaterUtils.hidesSubtree(ownRenderObject);
      // Traverse children in reverse paint order (top-most first) so overlays occlude controls painted below them.
      for (var i = children.length - 1; i >= 0; i--) {
        if (defersChildren) {
          deferred.add((element: children[i], ignored: ignored, outer: childOuter, covers: covers));
        } else if (walk(children[i], ignored, isTheater: isOverlay, outer: childOuter, covers: covers)) {
          found = true;
          break;
        }
        if (occluded) break;
      }
      if (!found && topHitTarget != null && identical(ownRenderObject, topHitTarget)) {
        occluded = true;
      }
      return found;
    }

    final inPlace = walk(root, const <RetrecUxIssue>{}) ? matchedIgnored : null;
    // Reached in place, the top hit target is in no deferred branch, and an in-place match lies inside it.
    final isTopInPlace = topHitTarget == null || isTopReached;
    // A portal in a deferred branch paints above the in-place content, so its disabled control takes the press. An
    // occlusion so far does not stop this: that target was walked in place and is not reached again. Covered entries
    // come after every other branch.
    occluded = false;
    for (var i = 0, j = 0; !occluded;) {
      final _FallbackBranch branch;
      if (i < deferred.length) {
        branch = deferred[i++];
      } else if (j < coveredBranches.length) {
        branch = coveredBranches[j++];
      } else {
        break;
      }
      if (walk(branch.element, branch.ignored, outer: branch.outer, covers: branch.covers)) return matchedIgnored;
    }
    if (inPlace == null || occluded) return null;
    // Not reached in place or occluding, the top hit target may be in a deferred portal drawn above the match that the
    // budget or a clip around the portal's owner kept from the walk.
    return (deferred.isEmpty && coveredBranches.isEmpty) || isTopInPlace ? inPlace : null;
  }
}

enum _GestureDetectorMatch { none, accepted, rejectedDevice }

/// A branch the disabled-control fallback walks after those it walks in place, as for `_SampleBranch`.
typedef _FallbackBranch = ({
  Element element,
  Set<RetrecUxIssue> ignored,
  RenderObject? outer,
  List<RenderObject> covers,
});
