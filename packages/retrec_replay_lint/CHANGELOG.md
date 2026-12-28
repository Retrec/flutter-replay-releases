# Changelog

## 1.0.6

- New rule `retrec_hide_outside_open_container` (`ERROR`): an `OpenContainer` inside a `RetrecHide` whose builders have
  no `RetrecHide` of their own.
- New rule `retrec_hide_inside_skeleton` (`WARNING`): a `RetrecHide` inside a `Skeletonizer`, which stops UI captures
  while the skeleton shows.
- `retrec_hide_around_copy_source` also checks `showAdaptiveDialog`, `showCupertinoDialog`, `showCupertinoModalPopup`,
  `showCupertinoSheet`, `SnackBar`, `ScaffoldState.showBottomSheet`, `CupertinoContextMenu.builder`, `ReorderableList`,
  `SliverReorderableList` and the suggestions of a `SearchAnchor`.
- New rule `retrec_navigator_observer_in_build` (`WARNING`): a `RetrecNavigatorObserver` created in `build`.
- `retrec_hide_in_removed_list_item` also checks `removeAllItems`.
- `hide: kReleaseMode`, `!kDebugMode` and other constants that depend on the build count as enabled. They counted as
  `false`, which silenced the rules.
- `retrec_hide_outside_hero` no longer reports a `placeholderBuilder` that shows the hidden child it is given, or a widget
  that hides itself in another file of the same package.
- A hide in a page or dialog that a button opens (`onPressed: () => showDialog(...)`) no longer counts as one around or in
  the button. It silenced `retrec_hide_outside_hero` and `retrec_hide_outside_open_container` for real gaps, and made
  other rules report correct code.
- The rules share one index per library, so the analysis takes less time.
- The README shows how to install the plugin from the release repository.

## 1.0.3

- The package is now `retrec_replay_lint` (`coryn_replay_lint` before), and its rules start with `retrec_`.
- `retrec_hide_outside_hero` and the other rules follow a `State` that extends `State<T>` through a base class, such as
  Riverpod's `ConsumerState`. They missed a `Hero` without a hide in one, and reported correct ones.
- A `RetrecHide` in a local variable that a closure uses counts as a hide.
- Dot shorthands are understood: `OverlayEntry entry = .new(...)` is checked, and `duration: .zero` counts as zero.
- `retrec_hide_painted_directly` also reports `child!.paint` passed as a callback, and a child typed by a type parameter.
- A constant `false` read through an import prefix counts as `false`, and a helper reached on a long and on a short path
  is followed on the short one.

## 0.3.0

- Initial analyzer plugin (`analysis_server_plugin`) with six RetrecHide privacy lint rules:
  - `retrec_hide_outside_hero` (`ERROR`)
  - `retrec_hide_in_removed_list_item` (`ERROR`)
  - `retrec_hide_in_animated_switch` (`WARNING` / `ERROR` for key+hide race)
  - `retrec_hide_around_copy_source` (`WARNING`)
  - `retrec_hide_image_of_widget` (`WARNING`)
  - `retrec_hide_painted_directly` (`ERROR`)
