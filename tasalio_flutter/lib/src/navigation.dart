import 'package:flutter/widgets.dart';

import 'client.dart';

/// A `$screen` for every page route by its name: `MaterialApp(navigatorObservers: [TasalioNavigatorObserver()])`,
/// or `GoRouter(observers: [TasalioNavigatorObserver()])`, where the name is the route's `name` or path template.
/// A name starting with `/` is reduced like a URL path: no query or fragment, each id, email or token segment `*`.
/// Dialogs, routes without a name and navigation while the app is in the background are left out. Use one observer
/// per navigator: a `ShellRoute` takes its own in `observers`.
class TasalioNavigatorObserver extends NavigatorObserver {
  TasalioNavigatorObserver({this.nameExtractor, this.routeFilter});

  /// The screen name of a route, or null to leave it out. Default: `settings.name`.
  final String? Function(RouteSettings settings)? nameExtractor;

  /// Which routes are screens. Default: page routes.
  final bool Function(Route<dynamic> route)? routeFilter;

  void _show(Route<dynamic>? route) {
    try {
      if (route == null || !(routeFilter?.call(route) ?? route is PageRoute)) return;
      final state = WidgetsBinding.instance.lifecycleState;
      if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) return;
      final name = nameExtractor != null ? nameExtractor!(route.settings) : route.settings.name;
      if (name != null && name.isNotEmpty) Tasalio.screen(name);
    } catch (_) {
      // the app's extractor or filter threw: no screen for this route
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(route);

  /// A replace below the top leaves the screen as it was.
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute?.isCurrent ?? false) _show(newRoute);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(previousRoute);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute?.isCurrent ?? false) _show(previousRoute);
  }
}
