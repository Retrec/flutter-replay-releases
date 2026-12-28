import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/error/error.dart';

import 'retrec_ast_utils.dart';

/// Reports content passed to an API that shows it in another route or the Overlay without
/// its own `RetrecHide`, when the call site sits under an enabled `RetrecHide`.
///
/// Because a public dialog or sheet can be opened from inside a hidden widget, this rule uses
/// `WARNING` severity and instructs developers to ignore with a comment after verifying.
class RetrecHideAroundCopySource extends AnalysisRule {
  RetrecHideAroundCopySource()
    : super(
        name: ruleName,
        description: 'Hide content passed to dialogs, sheets, menus, Draggable.feedback, CupertinoContextMenu, OverlayEntry or ReorderableListView where it is built.',
      );

  static const String ruleName = 'retrec_hide_around_copy_source';

  static const LintCode code = LintCode(
    ruleName,
    'Content shown in a route or the Overlay is not hidden by the RetrecHide around the widget that opens it; hide it where it is built, or suppress with // ignore: retrec_replay_lint/retrec_hide_around_copy_source after verifying the shown content is public.',
    correctionMessage: 'Wrap the widget built inside this dialog, sheet, menu, overlay or draggable copy in its own RetrecHide, or add an ignore comment if the shown content is public.',
    severity: DiagnosticSeverity.WARNING,
  );

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(RuleVisitorRegistry registry, RuleContext context) {
    final index = LibraryAstIndex(context);
    if (!index.hasEnabledRetrecHide) return;
    final visitor = _Visitor(this, index);
    registry.addMethodInvocation(this, visitor);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addDotShorthandConstructorInvocation(this, visitor);
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule, this.index);

  final RetrecHideAroundCopySource rule;
  final LibraryAstIndex index;

  static const Map<String, List<String>> _functionTargets = {
    'showDialog': ['builder'],
    'showAdaptiveDialog': ['builder'],
    'showGeneralDialog': ['pageBuilder'],
    'showCupertinoDialog': ['builder'],
    'showCupertinoModalPopup': ['builder'],
    'showCupertinoSheet': ['builder', 'pageBuilder', 'scrollableBuilder'],
    'showModalBottomSheet': ['builder'],
    'showBottomSheet': ['builder'],
    'showMenu': ['items'],
  };

  static const Map<String, List<String>> _constructorTargets = {
    'PopupMenuButton': ['itemBuilder'],
    'DropdownButton': ['items'],
    'DropdownButtonFormField': ['items'],
    'Draggable': ['feedback'],
    'LongPressDraggable': ['feedback'],
    'CupertinoContextMenu': ['child', 'builder'],
    'OverlayEntry': ['builder'],
    'SnackBar': ['content'],
    'ReorderableListView': ['children', 'itemBuilder'],
    'ReorderableList': ['itemBuilder'],
    'SliverReorderableList': ['itemBuilder'],
    'SearchAnchor': ['suggestionsBuilder'],
  };

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final ctor = asConstructorCall(node);
    if (ctor != null) {
      _checkArgs(node, _constructorTargets[ctor.typeName], ctor.argumentList);
      return;
    }
    // `ScaffoldState.showBottomSheet` takes its builder by position.
    final first = node.argumentList.arguments.firstOrNull;
    final isScaffoldState = node.realTarget?.staticType?.element?.name == 'ScaffoldState';
    if (isScaffoldState && node.methodName.name == 'showBottomSheet' && first is Expression) {
      final isCopy =
          index.hasEnabledRetrecHideAncestor(node, isThroughCallbacks: true) && !index.containsEnabledRetrecHide(first);
      if (isCopy) rule.reportAtNode(node);
      return;
    }
    _checkArgs(node, _functionTargets[node.methodName.name], node.argumentList);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) => _checkConstructor(node);

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) => _checkConstructor(node);

  void _checkConstructor(Expression node) {
    final ctor = asConstructorCall(node);
    if (ctor == null) return;
    _checkArgs(node, _constructorTargets[ctor.typeName], ctor.argumentList);
  }

  void _checkArgs(AstNode node, List<String>? argNames, ArgumentList argumentList) {
    if (argNames == null) return;
    if (!index.hasEnabledRetrecHideAncestor(node, isThroughCallbacks: true)) return;

    for (final name in argNames) {
      final arg = namedArgumentNode(argumentList, name);
      if (arg != null && !_buildsHide(arg.argumentExpression)) {
        // The view of a `SearchAnchor` shows its suggestions, so a hide there covers them.
        if (name == 'suggestionsBuilder' && _buildsHide(namedArgument(argumentList, 'viewBuilder'))) return;
        rule.reportAtNode(node);
        return;
      }
    }
  }

  /// Whether what [argument] builds has an enabled hide. A builder of suggestions can return a `Future`, which the index
  /// takes for a callback, so the body is searched, also that of a tear-off.
  bool _buildsHide(Expression? argument) {
    final body = switch (argument) {
      FunctionExpression(:final body) => body,
      SimpleIdentifier(:final ExecutableElement element) => index.declarationFor(element),
      _ => null,
    };
    return index.containsEnabledRetrecHide(body ?? argument);
  }
}
