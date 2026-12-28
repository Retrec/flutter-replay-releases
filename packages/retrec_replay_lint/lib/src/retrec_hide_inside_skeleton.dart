import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';

import 'retrec_ast_utils.dart';

/// Reports an enabled `RetrecHide` inside a `Skeletonizer` (`skeletonizer` package) that can be enabled: it paints its
/// child itself, so the SDK cannot mask the hide and stops UI captures while the skeleton shows.
class RetrecHideInsideSkeleton extends AnalysisRule {
  RetrecHideInsideSkeleton() : super(name: ruleName, description: 'Put RetrecHide around Skeletonizer, not inside it.');

  static const String ruleName = 'retrec_hide_inside_skeleton';

  static const LintCode code = LintCode(
    ruleName,
    'The replay gets no new images while this skeleton shows, because it paints the RetrecHide inside it itself.',
    correctionMessage:
        'Put RetrecHide around the skeleton with none inside, or wrap the inner RetrecHide in Skeleton.replace.',
    severity: DiagnosticSeverity.WARNING,
  );

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(RuleVisitorRegistry registry, RuleContext context) {
    final index = LibraryAstIndex(context);
    final visitor = _Visitor(this, index);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addDotShorthandConstructorInvocation(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule, this.index);

  final RetrecHideInsideSkeleton rule;
  final LibraryAstIndex index;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) => _check(node, node.constructorName);

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) =>
      _check(node, node.constructorName);

  @override
  void visitMethodInvocation(MethodInvocation node) => _check(node, node.methodName);

  void _check(AstNode node, AstNode name) {
    final call = asConstructorCall(node);
    if (call == null || !const {'Skeletonizer', 'SliverSkeletonizer'}.contains(call.typeName)) return;
    final enabled = namedArgument(call.argumentList, 'enabled');
    if (enabled != null && evaluateConstantBool(enabled) == false) return;
    if (index.containsEnabledRetrecHide(call.argumentList, isSkipped: _isNotPainted)) rule.reportAtNode(name);
  }

  /// Whether [argument] is the child of a `Skeleton.replace` or `Skeleton.ignore` that is on, which an enabled skeleton
  /// does not paint. It does paint the `replacement`.
  static bool _isNotPainted(NamedArgument argument) {
    if (argument.name.lexeme != 'child') return false;
    final node = argument.parent?.parent;
    final call = node == null ? null : asConstructorCall(node);
    if (call == null || call.typeName != 'Skeleton') return false;
    final name = switch (node) {
      InstanceCreationExpression() => node.constructorName.name?.name,
      DotShorthandConstructorInvocation() => node.constructorName.name,
      _ => null,
    };
    if (name != 'replace' && name != 'ignore') return false;
    final isOn = namedArgument(call.argumentList, name!);
    return isOn == null || evaluateConstantBool(isOn) == true;
  }
}
