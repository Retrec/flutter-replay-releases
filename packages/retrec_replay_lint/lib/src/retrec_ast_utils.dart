import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';

/// Maximum call / widget-class traversal depth when resolving widget subtrees or callers.
const int maxResolutionDepth = 3;

/// Normalized representation of a widget/class constructor call, covering both explicit
/// `const`/`new` (`InstanceCreationExpression`), implicit constructor calls (`MethodInvocation`
/// in analyzer 14+) and dot shorthands (`.new(...)`).
typedef ConstructorCall = ({String typeName, DartType? staticType, ArgumentList argumentList});

/// Returns [ConstructorCall] if [node] invokes a constructor (explicit or implicit); otherwise `null`.
ConstructorCall? asConstructorCall(AstNode node) {
  if (node is InstanceCreationExpression) {
    final type = node.staticType;
    final name = type is InterfaceType ? type.element.name : node.constructorName.type.name.lexeme;
    if (name == null) return null;
    return (typeName: name, staticType: type, argumentList: node.argumentList);
  }
  if (node is DotShorthandConstructorInvocation) {
    final type = node.staticType;
    final name = type is InterfaceType ? type.element.name : null;
    if (name == null) return null;
    return (typeName: name, staticType: type, argumentList: node.argumentList);
  }
  if (node is MethodInvocation) {
    final el = node.methodName.element;
    if (el is ConstructorElement || el is InterfaceElement) {
      final type = node.staticType;
      final name = type is InterfaceType ? type.element.name : node.methodName.name;
      if (name == null) return null;
      return (typeName: name, staticType: type, argumentList: node.argumentList);
    }
  }
  return null;
}

/// Whether [type] (or any of its supertypes) has simple name [name]. A type parameter counts as its bound.
bool isTypeOrSubtypeNamed(DartType? type, String name) {
  // A bound can be another type parameter. They form a cycle only in code that does not compile.
  final parameters = <TypeParameterElement>{};
  while (type is TypeParameterType && parameters.add(type.element)) {
    type = type.bound;
  }
  if (type is! InterfaceType) return false;
  if (type.element.name == name) return true;
  for (final supertype in type.allSupertypes) {
    if (supertype.element.name == name) return true;
  }
  return false;
}

/// Whether [node] constructs `RetrecHide` (from `retrec_replay`, or a local stub defining `RetrecHide`).
bool isRetrecHideCreation(AstNode node) {
  final call = asConstructorCall(node);
  if (call == null || call.typeName != 'RetrecHide') return false;
  final type = call.staticType;
  if (type is InterfaceType) {
    final uri = type.element.library.uri.toString();
    if (uri.startsWith('package:') && !uri.startsWith('package:retrec_replay/')) {
      return false;
    }
  }
  return true;
}

/// Evaluates a constant boolean expression when statically known; returns `null` for non-constant expressions and for
/// constants that depend on the build, such as `kReleaseMode`: the analyzer knows only its own environment.
bool? evaluateConstantBool(Expression expression) {
  if (expression is ParenthesizedExpression) {
    return evaluateConstantBool(expression.expression);
  }
  if (expression is BooleanLiteral) {
    return expression.value;
  }
  if (expression is PrefixExpression && expression.operator.type == TokenType.BANG) {
    final operand = evaluateConstantBool(expression.operand);
    return operand == null ? null : !operand;
  }
  if (expression is BinaryExpression) {
    final left = evaluateConstantBool(expression.leftOperand);
    final right = evaluateConstantBool(expression.rightOperand);
    if (expression.operator.type == TokenType.AMPERSAND_AMPERSAND) {
      if (left == false || right == false) return false;
      if (left == true && right == true) return true;
      return null;
    }
    if (expression.operator.type == TokenType.BAR_BAR) {
      if (left == true || right == true) return true;
      if (left == false && right == false) return false;
      return null;
    }
  }
  if (expression is SimpleIdentifier) {
    final element = expression.element;
    if (element is PropertyAccessorElement) {
      final variable = element.variable;
      if (variable.isConst) return _constantBool(variable);
    } else if (element is VariableElement && element.isConst) {
      return _constantBool(element);
    }
  }
  if (expression is PrefixedIdentifier || expression is PropertyAccess) {
    final element = expression is PrefixedIdentifier
        ? expression.element
        : (expression as PropertyAccess).propertyName.element;
    if (element is PropertyAccessorElement && element.variable.isConst) {
      return _constantBool(element.variable);
    }
  }
  return null;
}

/// Whether [expression] keeps one value while the app runs, also one such as `kDebugMode` that the analyzer cannot know.
bool isConstantBool(Expression expression) => switch (expression) {
  ParenthesizedExpression(:final expression) => isConstantBool(expression),
  BooleanLiteral() => true,
  PrefixExpression(:final operand) => isConstantBool(operand),
  BinaryExpression(:final leftOperand, :final rightOperand) =>
    isConstantBool(leftOperand) && isConstantBool(rightOperand),
  InstanceCreationExpression(:final isConst) => isConst,
  Identifier(:final element) => _isConstantVariable(element),
  PropertyAccess(:final propertyName) => _isConstantVariable(propertyName.element),
  _ => false,
};

bool _isConstantVariable(Element? element) {
  final variable = element is PropertyAccessorElement ? element.variable : element;
  return variable is VariableElement && variable.isConst;
}

bool? _constantBool(VariableElement variable) {
  if (_EnvironmentFinder.dependsOnEnvironment(variable, <VariableElement>{})) return null;
  return variable.computeConstantValue()?.toBoolValue();
}

class _EnvironmentFinder extends RecursiveAstVisitor<void> {
  _EnvironmentFinder(this.visited);

  final Set<VariableElement> visited;
  bool found = false;

  /// Follows constants, also into other libraries, to a `fromEnvironment` or `hasEnvironment` constructor.
  static bool dependsOnEnvironment(VariableElement variable, Set<VariableElement> visited) {
    if (!visited.add(variable)) return false;
    final finder = _EnvironmentFinder(visited);
    variable.constantInitializer?.accept(finder);
    return finder.found;
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (found) return;
    final element = node.element;
    if (element is ConstructorElement) {
      found = element.name == 'fromEnvironment' || element.name == 'hasEnvironment';
      return;
    }
    final variable = element is PropertyAccessorElement ? element.variable : element;
    if (variable is VariableElement && variable.isConst) found = dependsOnEnvironment(variable, visited);
  }
}

/// Returns the named argument expression with [name] from [argumentList], if present.
Expression? namedArgument(ArgumentList argumentList, String name) {
  for (final arg in argumentList.arguments) {
    if (arg is NamedArgument && arg.name.lexeme == name) {
      return arg.argumentExpression;
    }
  }
  return null;
}

/// Returns the [NamedArgument] node with [name] from [argumentList], if present.
NamedArgument? namedArgumentNode(ArgumentList argumentList, String name) {
  for (final arg in argumentList.arguments) {
    if (arg is NamedArgument && arg.name.lexeme == name) {
      return arg;
    }
  }
  return null;
}

/// Whether [node] is an enabled `RetrecHide`: `hide` omitted, constant `true`, or non-constant.
/// Constant `false` is never considered enabled. Nor is a hide with another `hideWhen` than
/// `RetrecHideWhen.always()`, also one not known here, such as a parameter: it covers glass and protects no private
/// content.
bool isEnabledRetrecHide(AstNode node) {
  if (!isRetrecHideCreation(node)) return false;
  final call = asConstructorCall(node)!;
  if (!_isAlways(namedArgument(call.argumentList, 'hideWhen'))) return false;
  final hideExpr = namedArgument(call.argumentList, 'hide');
  if (hideExpr == null) return true;
  return evaluateConstantBool(hideExpr) != false;
}

/// Whether [hideWhen] is omitted or known to be `RetrecHideWhen.always()`.
bool _isAlways(Expression? hideWhen) {
  if (hideWhen == null) return true;
  if (hideWhen is ParenthesizedExpression) return _isAlways(hideWhen.expression);
  if (isTypeOrSubtypeNamed(hideWhen.staticType, 'RetrecHideAlways')) return true;
  final reference = switch (hideWhen) {
    Identifier(:final element) => element,
    PropertyAccess(:final propertyName) => propertyName.element,
    _ => null,
  };
  final variable = reference is PropertyAccessorElement ? reference.variable : reference;
  if (variable is VariableElement && variable.isConst) {
    return isTypeOrSubtypeNamed(variable.computeConstantValue()?.type, 'RetrecHideAlways');
  }
  final constructor = switch (hideWhen) {
    InstanceCreationExpression(:final constructorName) => constructorName.name?.name,
    DotShorthandConstructorInvocation(:final constructorName) => constructorName.name,
    _ => null,
  };
  return constructor == 'always';
}

/// Whether what is inside [node] is not part of the widget subtree it is written in: a callback that runs on an event,
/// such as `onPressed`, or a call that opens a route, dialog, sheet or snack bar, such as `showDialog`. Neither returns
/// a widget. The closure of a `forEach` runs in place and can add widgets to a list.
bool isOutsideSubtree(AstNode node) {
  if (_isCallThatOpensElsewhere(node)) return true;
  final function = switch (node) {
    FunctionExpression(:final FunctionDeclaration parent) => parent.declaredFragment?.element,
    final FunctionExpression closure => closure.declaredFragment?.element,
    final MethodDeclaration method => method.declaredFragment?.element,
    _ => null,
  };
  if (function == null || !_returnsNoWidget(function.returnType)) return false;
  final call = node.parent?.parent;
  return !(node.parent is ArgumentList && call is MethodInvocation && call.methodName.name == 'forEach');
}

bool _buildsWidget(DartType? type) => type is FunctionType && isTypeOrSubtypeNamed(type.returnType, 'Widget');

bool _isCallThatOpensElsewhere(AstNode node) => node is MethodInvocation && _opensElsewhere(node.staticType);

bool _returnsNoWidget(DartType? type) => type is VoidType || (type?.isDartCoreNull ?? false) || _opensElsewhere(type);

bool _opensElsewhere(DartType? type) =>
    type != null &&
    (type.isDartAsyncFuture || type.isDartAsyncFutureOr || isTypeOrSubtypeNamed(type, 'ScaffoldFeatureController'));

/// Whether [expression] is statically known to be `Duration.zero` or `Duration(microseconds: 0)` etc.
bool isZeroDuration(Expression expression) {
  if (expression is ParenthesizedExpression) {
    return isZeroDuration(expression.expression);
  }
  if (expression is PrefixedIdentifier &&
      expression.prefix.name == 'Duration' &&
      expression.identifier.name == 'zero') {
    return true;
  }
  if (expression is PropertyAccess &&
      expression.propertyName.name == 'zero' &&
      isTypeOrSubtypeNamed(expression.staticType, 'Duration')) {
    return true;
  }
  if (expression is DotShorthandPropertyAccess &&
      expression.propertyName.name == 'zero' &&
      isTypeOrSubtypeNamed(expression.staticType, 'Duration')) {
    return true;
  }
  final call = asConstructorCall(expression);
  if (call != null && call.typeName == 'Duration') {
    final args = call.argumentList.arguments;
    if (args.isEmpty) return true;
    for (final arg in args) {
      final expr = arg.argumentExpression;
      if (expr is! IntegerLiteral || expr.value != 0) return false;
    }
    return true;
  }
  return false;
}

/// Records in [visited] that [node] is explored at [depth]. Returns `false` if it was already explored at that depth or a
/// shallower one: from a deeper one, [maxResolutionDepth] may have cut the search short.
bool markVisited(Map<AstNode, int> visited, AstNode node, int depth) {
  final previous = visited[node];
  if (previous != null && previous <= depth) return false;
  visited[node] = depth;
  return true;
}

/// Collects simple variable/field identifier names read inside [node].
Set<String> readIdentifierNames(AstNode node) {
  final names = <String>{};
  node.accept(_IdentifierCollector(names));
  return names;
}

class _IdentifierCollector extends RecursiveAstVisitor<void> {
  _IdentifierCollector(this.names);
  final Set<String> names;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (node.inDeclarationContext()) return;
    final parent = node.parent;
    if (parent is ConstructorName || parent is NamedType) return;
    final element = node.element;
    if (element is LocalVariableElement ||
        element is FormalParameterElement ||
        element is PropertyAccessorElement ||
        element is FieldElement ||
        element is TopLevelVariableElement) {
      names.add(node.name);
    }
  }
}

/// Indexes declarations across all compilation units in the current library so rules can
/// follow helper methods, getters, local variables, and same-library widget classes up to
/// [maxResolutionDepth] calls deep, while stopping cleanly at compiled packages.
final class LibraryAstIndex {
  /// The index of the library in [context]. All rules that check one library share it.
  factory LibraryAstIndex(RuleContext context) => _shared[context] ??= LibraryAstIndex._(context);

  LibraryAstIndex._(RuleContext context) : units = [for (final u in context.allUnits) u.unit] {
    for (final unit in units) {
      unit.accept(_IndexBuilder(this));
    }
  }

  static final Expando<LibraryAstIndex> _shared = Expando<LibraryAstIndex>();

  final List<CompilationUnit> units;
  final Map<Element, AstNode> _declarations = <Element, AstNode>{};
  final Map<ClassElement, List<MethodDeclaration>> _widgetBuildMethods = <ClassElement, List<MethodDeclaration>>{};
  final Map<Element, List<AstNode>> _callSites = <Element, List<AstNode>>{};
  final Map<ClassElement, bool> _hidesItselfInOtherFile = <ClassElement, bool>{};
  bool? _hasEnabledHideInLibrary;

  /// Whether any unit in this library constructs an enabled `RetrecHide`.
  bool get hasEnabledRetrecHide {
    final cached = _hasEnabledHideInLibrary;
    if (cached != null) return cached;
    final finder = _EnabledHideInUnitFinder();
    for (final unit in units) {
      unit.accept(finder);
      if (finder.found) return _hasEnabledHideInLibrary = true;
    }
    return _hasEnabledHideInLibrary = false;
  }

  /// Whether [subtree] builds an enabled `RetrecHide`, following local variables, same-library
  /// functions/methods/getters, and same-library `StatelessWidget`/`StatefulWidget` classes
  /// up to [maxResolutionDepth] calls deep. Leaves out what is [isOutsideSubtree] and the named arguments that
  /// [isSkipped] accepts.
  bool containsEnabledRetrecHide(
    AstNode? subtree, {
    int depth = 0,
    Map<AstNode, int>? visited,
    bool Function(NamedArgument argument)? isSkipped,
  }) {
    if (subtree == null) return false;
    final seen = visited ?? <AstNode, int>{};
    if (!markVisited(seen, subtree, depth)) return false;
    final finder = _SubtreeHideFinder(this, depth, seen, isSkipped);
    subtree.accept(finder);
    return finder.found;
  }

  /// Whether [node] has an enabled `RetrecHide` ancestor in the same build method/function, or
  /// in resolvable callers (helper method calls or same-library widget instantiations) up to
  /// [maxResolutionDepth] levels deep. The walk ends at a node that [isOutsideSubtree]. With
  /// [isThroughCallbacks] it ends only where it leaves the builder of a route or dialog, such as that of `showDialog`.
  bool hasEnabledRetrecHideAncestor(
    AstNode node, {
    int depth = 0,
    Map<AstNode, int>? visited,
    bool isThroughCallbacks = false,
  }) {
    final seen = visited ?? <AstNode, int>{};
    if (!markVisited(seen, node, depth)) return false;

    // A tear-off, such as `builder: _buildPage`, is itself the builder.
    var isInBuilder = node is Expression && _buildsWidget(node.staticType);
    AstNode? current = node.parent;
    while (current != null) {
      if (isEnabledRetrecHide(current)) {
        return true;
      }
      final isOutside = isOutsideSubtree(current);
      if (isOutside && (!isThroughCallbacks || (isInBuilder && current is MethodInvocation))) return false;
      if (current is FunctionExpression) isInBuilder = _buildsWidget(current.staticType);
      if (current is VariableDeclaration) {
        for (final ref in localVariableReferences(current)) {
          if (hasEnabledRetrecHideAncestor(
            ref,
            depth: depth + 1,
            visited: seen,
            isThroughCallbacks: isThroughCallbacks,
          )) {
            return true;
          }
        }
      }
      if (current is MethodDeclaration || current is FunctionDeclaration) {
        break;
      }
      current = current.parent;
    }

    if (depth >= maxResolutionDepth || current == null) return false;

    for (final site in callerSitesForEnclosing(current)) {
      if (hasEnabledRetrecHideAncestor(site, depth: depth + 1, visited: seen, isThroughCallbacks: isThroughCallbacks)) {
        return true;
      }
    }
    return false;
  }

  /// Returns all same-library call/instantiation sites that invoke [enclosing]
  /// (a [FunctionDeclaration] or [MethodDeclaration], including `build` methods of
  /// `StatelessWidget`/`State<T>`).
  List<AstNode> callerSitesForEnclosing(AstNode enclosing) {
    final callerKeys = <Element>[];
    if (enclosing is FunctionDeclaration) {
      final el = enclosing.declaredFragment?.element;
      if (el != null) callerKeys.add(el);
    } else if (enclosing is MethodDeclaration) {
      final el = enclosing.declaredFragment?.element;
      if (el != null) {
        callerKeys.add(el);
        if (enclosing.name.lexeme == 'build') {
          final enclosingClass = enclosing.parent?.parent;
          if (enclosingClass is ClassDeclaration) {
            final classEl = enclosingClass.declaredFragment?.element;
            if (classEl != null) {
              callerKeys.add(classEl);
              final widgetClass = _widgetClassForState(classEl);
              if (widgetClass != null) callerKeys.add(widgetClass);
            }
          }
        }
      }
    }

    final sites = <AstNode>[];
    for (final key in callerKeys) {
      final list = _callSites[key];
      if (list != null) sites.addAll(list);
    }
    return sites;
  }

  /// Resolves all read references to a local variable declared by [declaration] within its enclosing function body.
  List<SimpleIdentifier> localVariableReferences(VariableDeclaration declaration) {
    final element = declaration.declaredFragment?.element;
    if (element is! LocalVariableElement) return const [];
    AstNode? scope = declaration.parent;
    while (scope != null && scope is! FunctionBody) {
      scope = scope.parent;
    }
    if (scope == null) return const [];
    final refs = <SimpleIdentifier>[];
    scope.accept(_LocalVarRefFinder(element, refs));
    return refs;
  }

  /// Resolves the values a local variable gets: its initializer and assignments, in the function that declares it. A
  /// closure may read it, so that function is not always the innermost one around [identifier].
  List<Expression> localVariableValues(SimpleIdentifier identifier) {
    final element = identifier.element;
    if (element is! LocalVariableElement) return const [];
    final results = <Expression>[];
    final declaredAt = element.firstFragment.offset;
    AstNode? scope = identifier.parent;
    while (scope != null && !(scope is FunctionBody && scope.offset <= declaredAt && declaredAt < scope.end)) {
      scope = scope.parent;
    }
    if (scope == null) return const [];
    scope.accept(_LocalVarValueFinder(element, results));
    return results;
  }

  AstNode? declarationFor(Element? element) {
    if (element == null) return null;
    final direct = _declarations[element];
    if (direct != null) return direct;
    if (element is PropertyAccessorElement) {
      return _declarations[element.variable];
    }
    return null;
  }

  List<MethodDeclaration>? buildMethodsFor(ClassElement? element) {
    if (element == null) return null;
    return _widgetBuildMethods[element];
  }

  /// Whether [widget], declared in another library of the same package, builds a `RetrecHide` itself. That library is only
  /// parsed, so just its own `build` methods are searched, by name.
  bool hidesItselfInOtherFile(ClassElement widget) => _hidesItselfInOtherFile[widget] ??= _findHideInOtherFile(widget);

  bool _findHideInOtherFile(ClassElement widget) {
    final library = units.firstOrNull?.declaredFragment?.element;
    final other = widget.library;
    if (library == null || other == library || !isTypeOrSubtypeNamed(widget.thisType, 'Widget')) return false;
    final isSamePackage =
        other.uri.isScheme('package') &&
        library.uri.isScheme('package') &&
        other.uri.pathSegments.first == library.uri.pathSegments.first;
    if (!isSamePackage) return false;
    final parsed = other.session.getParsedLibraryByElement(other);
    if (parsed is! ParsedLibraryResult) return false;
    for (final unit in parsed.units) {
      for (final declaration in unit.unit.declarations.whereType<ClassDeclaration>()) {
        final stateArguments = declaration.extendsClause?.superclass.typeArguments?.arguments;
        final isWidget = declaration.namePart.typeName.lexeme == widget.name;
        final isState = stateArguments?.any((type) => type is NamedType && type.name.lexeme == widget.name) ?? false;
        if (!isWidget && !isState) continue;
        final finder = _ParsedHideFinder();
        _IndexBuilder._findBuildMethod(declaration)?.body.accept(finder);
        if (finder.found) return true;
      }
    }
    return false;
  }

  /// The widget class of a `State<T>`, also one that extends it through a base class such as Riverpod's `ConsumerState`.
  /// `null` for a generic base class itself, whose `T` is a type parameter.
  static ClassElement? _widgetClassForState(ClassElement stateClass) {
    for (final supertype in stateClass.allSupertypes) {
      final element = supertype.element;
      if (element.name != 'State' || !element.library.uri.toString().startsWith('package:flutter/')) continue;
      final arg = supertype.typeArguments.firstOrNull;
      final widget = arg is InterfaceType ? arg.element : null;
      return widget is ClassElement ? widget : null;
    }
    return null;
  }
}

/// Finds an enabled `RetrecHide` in unresolved code, where a constructor without `const` or `new` is a method invocation.
class _ParsedHideFinder extends RecursiveAstVisitor<void> {
  static final _always = RegExp(r'^(?:const )?(?:(?:RetrecHideWhen)?\.always|RetrecHideAlways)\(\)$');
  static final RegExp _eventName = RegExp('^on[A-Z]');

  bool found = false;

  /// Without types, only the name of `onPressed` tells that its hide is in another route or dialog.
  @override
  void visitNamedArgument(NamedArgument node) {
    if (!_eventName.hasMatch(node.name.lexeme)) super.visitNamedArgument(node);
  }

  /// A local function that returns no widget is a callback, such as `void open() => showDialog(...)`.
  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    final type = node.returnType;
    if (type is NamedType && const {'void', 'Future', 'FutureOr'}.contains(type.name.lexeme)) return;
    super.visitFunctionDeclaration(node);
  }

  void _check(String name, ArgumentList arguments) {
    if (name != 'RetrecHide') return;
    final hide = namedArgument(arguments, 'hide');
    if (hide is BooleanLiteral && !hide.value) return;
    final hideWhen = namedArgument(arguments, 'hideWhen');
    if (hideWhen == null || _always.hasMatch(hideWhen.toSource())) found = true;
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    _check(node.constructorName.type.name.lexeme, node.argumentList);
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _check(node.methodName.name, node.argumentList);
    super.visitMethodInvocation(node);
  }
}

class _EnabledHideInUnitFinder extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (found) return;
    if (isEnabledRetrecHide(node)) {
      found = true;
      return;
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) {
    if (found) return;
    if (isEnabledRetrecHide(node)) {
      found = true;
      return;
    }
    super.visitDotShorthandConstructorInvocation(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (found) return;
    if (isEnabledRetrecHide(node)) {
      found = true;
      return;
    }
    super.visitMethodInvocation(node);
  }
}

class _LocalVarRefFinder extends RecursiveAstVisitor<void> {
  _LocalVarRefFinder(this.target, this.refs);
  final LocalVariableElement target;
  final List<SimpleIdentifier> refs;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (!node.inDeclarationContext() && node.element == target) {
      refs.add(node);
    }
  }
}

class _LocalVarValueFinder extends RecursiveAstVisitor<void> {
  _LocalVarValueFinder(this.target, this.results);
  final LocalVariableElement target;
  final List<Expression> results;

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    if (node.declaredFragment?.element == target && node.initializer != null) {
      results.add(node.initializer!);
    }
    super.visitVariableDeclaration(node);
  }

  @override
  void visitAssignmentExpression(AssignmentExpression node) {
    final left = node.leftHandSide;
    if (left is SimpleIdentifier && left.element == target) {
      results.add(node.rightHandSide);
    }
    super.visitAssignmentExpression(node);
  }
}

class _SubtreeHideFinder extends RecursiveAstVisitor<void> {
  _SubtreeHideFinder(this.index, this.depth, this.visited, this.isSkipped);

  final LibraryAstIndex index;
  final int depth;
  final Map<AstNode, int> visited;
  final bool Function(NamedArgument argument)? isSkipped;
  bool found = false;

  @override
  void visitFunctionExpression(FunctionExpression node) {
    if (found || isOutsideSubtree(node)) return;
    super.visitFunctionExpression(node);
  }

  @override
  void visitNamedArgument(NamedArgument node) {
    if (found || (isSkipped?.call(node) ?? false)) return;
    super.visitNamedArgument(node);
  }

  void _checkConstructorBuild(DartType? type) {
    if (found || depth >= maxResolutionDepth) return;
    if (type is InterfaceType && type.element is ClassElement) {
      final builds = index.buildMethodsFor(type.element as ClassElement);
      if (builds != null) {
        for (final build in builds) {
          if (index.containsEnabledRetrecHide(build.body, depth: depth + 1, visited: visited, isSkipped: isSkipped)) {
            found = true;
            return;
          }
        }
      } else if (index.hidesItselfInOtherFile(type.element as ClassElement)) {
        found = true;
      }
    }
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (found) return;
    if (isEnabledRetrecHide(node)) {
      found = true;
      return;
    }
    super.visitInstanceCreationExpression(node);
    _checkConstructorBuild(node.staticType);
  }

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) {
    if (found) return;
    if (isEnabledRetrecHide(node)) {
      found = true;
      return;
    }
    super.visitDotShorthandConstructorInvocation(node);
    _checkConstructorBuild(node.staticType);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (found) return;
    if (isEnabledRetrecHide(node)) {
      found = true;
      return;
    }
    if (isOutsideSubtree(node)) return;
    super.visitMethodInvocation(node);
    if (found || depth >= maxResolutionDepth) return;
    final call = asConstructorCall(node);
    if (call != null) {
      _checkConstructorBuild(call.staticType);
      return;
    }
    final decl = index.declarationFor(node.methodName.element);
    if (decl != null &&
        index.containsEnabledRetrecHide(decl, depth: depth + 1, visited: visited, isSkipped: isSkipped)) {
      found = true;
    }
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (found) return;
    final parent = node.parent;
    if (parent is MethodInvocation && identical(parent.methodName, node)) return;
    if (depth >= maxResolutionDepth) return;

    final element = node.element;
    if (element is ExecutableElement && _returnsNoWidget(element.returnType)) return;
    if (element is LocalVariableElement) {
      for (final value in index.localVariableValues(node)) {
        if (index.containsEnabledRetrecHide(value, depth: depth + 1, visited: visited, isSkipped: isSkipped)) {
          found = true;
          return;
        }
      }
      return;
    }
    final decl = index.declarationFor(element);
    if (decl != null &&
        index.containsEnabledRetrecHide(decl, depth: depth + 1, visited: visited, isSkipped: isSkipped)) {
      found = true;
    }
  }
}

class _IndexBuilder extends RecursiveAstVisitor<void> {
  _IndexBuilder(this.index);
  final LibraryAstIndex index;

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    final el = node.declaredFragment?.element;
    if (el != null) index._declarations[el] = node.functionExpression.body;
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    final el = node.declaredFragment?.element;
    if (el != null) index._declarations[el] = node.body;
    super.visitMethodDeclaration(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    final el = node.declaredFragment?.element;
    if (el != null && node.initializer != null) {
      index._declarations[el] = node.initializer!;
    }
    super.visitVariableDeclaration(node);
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final classEl = node.declaredFragment?.element;
    if (classEl != null) {
      final buildMethod = _findBuildMethod(node);
      if (buildMethod != null) {
        (index._widgetBuildMethods[classEl] ??= <MethodDeclaration>[]).add(buildMethod);
        final widgetClass = LibraryAstIndex._widgetClassForState(classEl);
        if (widgetClass != null) {
          (index._widgetBuildMethods[widgetClass] ??= <MethodDeclaration>[]).add(buildMethod);
        }
      }
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final el = node.methodName.element;
    if (el != null) {
      (index._callSites[el] ??= <AstNode>[]).add(node);
    }
    final call = asConstructorCall(node);
    if (call != null) {
      final type = call.staticType;
      if (type is InterfaceType && type.element is ClassElement) {
        (index._callSites[type.element] ??= <AstNode>[]).add(node);
      }
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final type = node.staticType;
    if (type is InterfaceType && type.element is ClassElement) {
      (index._callSites[type.element] ??= <AstNode>[]).add(node);
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitDotShorthandConstructorInvocation(DotShorthandConstructorInvocation node) {
    final type = node.staticType;
    if (type is InterfaceType && type.element is ClassElement) {
      (index._callSites[type.element] ??= <AstNode>[]).add(node);
    }
    super.visitDotShorthandConstructorInvocation(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    final parent = node.parent;
    if (parent is MethodInvocation && identical(parent.methodName, node)) return;
    final el = node.element;
    if (el is PropertyAccessorElement || el is ExecutableElement) {
      (index._callSites[el!] ??= <AstNode>[]).add(node);
    }
    super.visitSimpleIdentifier(node);
  }

  static MethodDeclaration? _findBuildMethod(ClassDeclaration cls) {
    final body = cls.body;
    if (body is! BlockClassBody) return null;
    for (final member in body.members) {
      if (member is MethodDeclaration && member.name.lexeme == 'build') {
        return member;
      }
    }
    return null;
  }
}
