import 'package:package_info_plus/package_info_plus.dart';

/// Reads the installed build's version name -- the pubspec version plus
/// the short git commit it was built from (`-dirty` if the working tree
/// had uncommitted changes).
///
/// Returns the version name, e.g. `1.0.0-a1c35ea`.
Future<String> loadAppVersion() async =>
    (await PackageInfo.fromPlatform()).version;
