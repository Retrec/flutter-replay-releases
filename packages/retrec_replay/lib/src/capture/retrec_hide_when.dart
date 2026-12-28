import 'package:flutter/rendering.dart';

/// When a `RetrecHide` hides its child.
sealed class RetrecHideWhen {
  const RetrecHideWhen._();

  /// On every UI capture. The default, for private content.
  const factory RetrecHideWhen.always() = RetrecHideAlways;

  /// Only on a UI capture on which other hidden content overlaps the widget, or comes within [additionalRadius] logical
  /// pixels of it, while the capture is taken. The whole widget is then black; otherwise it is recorded as it looks.
  ///
  /// Hidden content inside the widget counts too, and so does another such widget while it is black. A widget that
  /// composites with a [Layer] class of its own is black on every capture, because the SDK cannot draw it.
  ///
  /// Use it for a widget that shows a blurred or bent copy of what lies below it, such as a glass navigation bar.
  /// **It is no protection for private content of the widget itself.**
  const factory RetrecHideWhen.onOtherHiddenUnderneath({required double additionalRadius}) =
      RetrecHideOnOtherHiddenUnderneath;
}

/// See [RetrecHideWhen.always].
final class RetrecHideAlways extends RetrecHideWhen {
  const RetrecHideAlways() : super._();

  @override
  bool operator ==(Object other) => other is RetrecHideAlways;

  @override
  int get hashCode => (RetrecHideAlways).hashCode;
}

/// See [RetrecHideWhen.onOtherHiddenUnderneath].
final class RetrecHideOnOtherHiddenUnderneath extends RetrecHideWhen {
  const RetrecHideOnOtherHiddenUnderneath({required this.additionalRadius}) : super._();

  /// How far around itself the widget can draw from, in logical pixels: at least three times the sigma of its blur, plus
  /// how far a lens moves the content.
  /// A larger one only hides the widget more often.
  ///
  /// Pass one value for the largest effect the widget ever has.
  ///
  /// It is measured in the coordinates of the `RetrecHide`: a scale around it enlarges the radius too, and one inside it
  /// must be included. Negative values are treated as zero. [double.infinity] hides the widget whenever other hidden
  /// content is on the capture, as [double.nan] does.
  final double additionalRadius;

  @override
  bool operator ==(Object other) =>
      other is RetrecHideOnOtherHiddenUnderneath && other.additionalRadius == additionalRadius;

  @override
  int get hashCode => additionalRadius.hashCode;
}
