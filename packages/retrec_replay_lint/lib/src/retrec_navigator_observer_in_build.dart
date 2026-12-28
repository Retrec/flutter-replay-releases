import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/error/error.dart';

import 'retrec_ast_utils.dart';

/// Reports a `RetrecNavigatorObserver` created in a `build` method: each rebuild replaces it with one that does not
/// know the open routes, and the replaced one can keep UI captures off until the app restarts.
class RetrecNavigatorObserverInBuild extends AnalysisRule {
  RetrecNavigatorObserverInBuild()
    : super(name: ruleName, description: 'Keep one RetrecNavigatorObserver per Navigator, not a new one per build.');

  static const String ruleName = 'retrec_navigator_observer_in_build';

  static const LintCode code = LintCode(
    ruleName,
    'A RetrecNavigatorObserver created in build is replaced on every rebuild; the old one can keep UI captures off until the app restarts.',
    correctionMessage: 'Keep the observer in a State field and dispose it in State.dispose.',
    severity: DiagnosticSeverity.WARNING,
  );

  @override
  DiagnosticCode get diagnosticCode => code;

  @override
  void registerNodeProcessors(RuleVisitorRegistry registry, RuleContext context) {
    final visitor = _Visitor(this, LibraryAstIndex(context));
    registry.addInstanceCreationExpression(this, visitor);
    registry.addDotShorthandConstructorInvocation(this, visitor);
    registry.addMethodInvocation(this, visitor);
  }
}

class _Visitor extends SimpleAstVisitor<void> {
  _Visitor(this.rule, this.index);

  final RetrecNavigatorObserverInBuild rule;
  final LibraryAstIndex index;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) => _check(node);

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) => _check(node);

  @override
  void visitMethodInvocation(MethodInvocation node) => _check(node);

  void _check(AstNode node) {
    final call = asConstructorCall(node);
    if (call == null || !isTypeOrSubtypeNamed(call.staticType, 'RetrecNavigatorObserver')) return;
    if (_runsInBuild(node, 0, <AstNode, int>{})) rule.reportAtNode(node);
  }

  /// Whether [node] runs on each build: in a `build(BuildContext)` method, a widget builder inside it, or a
  /// same-library helper called from there.
  bool _runsInBuild(AstNode node, int depth, Map<AstNode, int> visited) {
    if (!markVisited(visited, node, depth)) return false;
    for (AstNode? current = node.parent; current != null; current = current.parent) {
      if (current is AssignmentExpression && current.operator.type == TokenType.QUESTION_QUESTION_EQ) return false;
      if (current is FunctionExpression && current.parent is! FunctionDeclaration) {
        // Other closures run once (`useMemoized`) or on an event.
        final type = current.declaredFragment?.element.returnType;
        if (!isTypeOrSubtypeNamed(type, 'Widget')) return false;
      }
      if (current is MethodDeclaration && _isBuild(current)) return true;
      if (current is MethodDeclaration || current is FunctionDeclaration) {
        if (depth >= maxResolutionDepth) return false;
        return index.callerSitesForEnclosing(current).any((site) => _runsInBuild(site, depth + 1, visited));
      }
    }
    return false;
  }

  /// A Riverpod notifier's `build()` takes no `BuildContext` and runs once.
  static bool _isBuild(MethodDeclaration method) =>
      method.name.lexeme == 'build' &&
      (method.declaredFragment?.element.formalParameters.any((p) => isTypeOrSubtypeNamed(p.type, 'BuildContext')) ??
          false);
}
