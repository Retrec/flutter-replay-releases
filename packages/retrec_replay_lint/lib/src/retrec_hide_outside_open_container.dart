import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';

import 'retrec_ast_utils.dart';

/// Reports an `OpenContainer` (`animations` package) under an enabled `RetrecHide` whose `closedBuilder` or
/// `openBuilder` builds no enabled `RetrecHide`: it draws both in a new route while it opens and closes.
class RetrecHideOutsideOpenContainer extends AnalysisRule {
  RetrecHideOutsideOpenContainer()
    : super(name: ruleName, description: 'Put RetrecHide inside the builders of OpenContainer, not only around it.');

  static const String ruleName = 'retrec_hide_outside_open_container';

  static const LintCode code = LintCode(
    ruleName,
    'OpenContainer draws this content in a new route while it opens and closes, outside the RetrecHide around it.',
    correctionMessage: 'Wrap the widget that this builder returns in RetrecHide.',
    severity: DiagnosticSeverity.ERROR,
  );

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(RuleVisitorRegistry registry, RuleContext context) {
    final index = LibraryAstIndex(context);
    if (!index.hasEnabledRetrecHide) return;
    final visitor = _Visitor(this, index);
    registry.addInstanceCreationExpression(this, visitor);
    registry.addDotShorthandConstructorInvocation(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule, this.index);

  final RetrecHideOutsideOpenContainer rule;
  final LibraryAstIndex index;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) => _check(node);

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) => _check(node);

  @override
  void visitMethodInvocation(MethodInvocation node) => _check(node);

  void _check(AstNode node) {
    final call = asConstructorCall(node);
    if (call == null || call.typeName != 'OpenContainer') return;
    if (!index.hasEnabledRetrecHideAncestor(node)) return;
    for (final name in const ['closedBuilder', 'openBuilder']) {
      final builder = namedArgumentNode(call.argumentList, name);
      if (builder != null && !index.containsEnabledRetrecHide(builder.argumentExpression)) rule.reportAtNode(builder);
    }
  }
}
