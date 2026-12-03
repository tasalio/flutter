import 'package:flutter/widgets.dart';

import 'client.dart';

/// A `$screen` for every page route by its name: `MaterialApp(navigatorObservers: [TasalioNavigatorObserver()])`,
/// or `GoRouter(observers: [TasalioNavigatorObserver()])`, where the name is the route's `name` or path template.
/// Dialogs and routes without a name are left out.
class TasalioNavigatorObserver extends NavigatorObserver {
  void _show(Route<dynamic>? route) {
    final name = route is PageRoute ? route.settings.name : null;
    if (name != null && name.isNotEmpty) Tasalio.screen(name);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) => _show(newRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(previousRoute);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute?.isCurrent ?? false) _show(previousRoute);
  }
}
