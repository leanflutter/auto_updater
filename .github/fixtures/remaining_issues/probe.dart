import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:auto_updater/auto_updater.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:winsparkle/winsparkle.dart';

final env = Platform.environment;
final scenario = env['UPDATER_CASE']!;
final result = File(env['UPDATER_RESULT']!);
final events = <String>[];
final requests = <String>[];
final finished = Completer<void>();
String? nativeError;

void record() {
  result.writeAsStringSync(
    jsonEncode({
      'case': scenario,
      'events': events,
      'requests': requests,
      'error': nativeError,
    }),
  );
}

class Probe with UpdaterListener {
  @override
  void onUpdaterError(UpdaterError? error) {
    nativeError = error?.message;
    events.add('error');
    if (!finished.isCompleted) finished.complete();
  }

  @override
  void onUpdaterCheckingForUpdate(Appcast? appcast) {}

  @override
  void onUpdaterUpdateAvailable(AppcastItem? item) {
    events.add('available');
    if (scenario.startsWith('check-') && !finished.isCompleted) {
      finished.complete();
    }
  }

  @override
  void onUpdaterUpdateNotAvailable(UpdaterError? error) {
    if (!finished.isCompleted) {
      finished.completeError(StateError('No update was offered: $error'));
    }
  }

  @override
  void onUpdaterUpdateDownloaded(AppcastItem? item) {
    events.add('downloaded');
  }

  @override
  Future<void> onUpdaterBeforeQuitForUpdate(AppcastItem? item) async {
    events.add('shutdown');
    if (Platform.isWindows &&
        (scenario == 'success' || scenario == 'msi-failure')) {
      record();
      await ServicesBinding.instance.exitApplication(AppExitType.required);
    } else if (Platform.isMacOS &&
        scenario == 'success' &&
        !finished.isCompleted) {
      finished.complete();
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final servers = <HttpServer>[];
  try {
    autoUpdater.addListener(Probe());
    if (Platform.isWindows) {
      final native = loadWinSparkle();
      using((arena) {
        native.win_sparkle_set_registry_path(
          'Software\\LeanFlutter\\RemainingIssues-$pid'
              .toNativeUtf8(allocator: arena)
              .cast(),
        );
        if (native.win_sparkle_set_eddsa_public_key(
              env['UPDATER_PUBLIC_KEY']!.toNativeUtf8(allocator: arena).cast(),
            ) !=
            1) {
          throw StateError('Fixture public key was rejected');
        }
      });
      native.win_sparkle_set_automatic_check_for_updates(0);
    }

    final installer = File(env['UPDATER_INSTALLER']!);
    final signature = env['UPDATER_SIGNATURE']!;
    final extension = Platform.isWindows ? 'msi' : 'zip';
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(http);
    final origin = 'http://127.0.0.1:${http.port}';
    String? secureOrigin;
    final tls = scenario.contains('tls');
    if (tls) {
      final secure = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(env['UPDATER_CERT']!)
          ..usePrivateKey(env['UPDATER_CERT_KEY']!),
      );
      servers.add(secure);
      secureOrigin = 'https://127.0.0.1:${secure.port}';
    }
    final downloadOrigin = scenario == 'installer-tls' ? secureOrigin! : origin;
    final enclosure = '$downloadOrigin/update.$extension';
    Future<void> serve(HttpRequest request) async {
      requests.add(request.uri.path);
      final response = request.response;
      if (request.uri.path == '/appcast.xml') {
        if (scenario == 'feed-404') {
          response.statusCode = 404;
        } else {
          final invalidSignature =
              '${signature.startsWith('A') ? 'B' : 'A'}${signature.substring(1)}';
          final args = const HtmlEscape(HtmlEscapeMode.attribute).convert(
            '/qn /norestart /l*v "${env['UPDATER_MSI_LOG'] ?? ''}"'
            '${scenario == 'msi-failure' ? ' FAIL_UPDATE=1' : ''}',
          );
          response.headers.contentType = ContentType('application', 'xml');
          response.write('''<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Reproduction</title><item><title>Test release</title>
<sparkle:version>2.0.0</sparkle:version><sparkle:shortVersionString>2.0.0</sparkle:shortVersionString>
<enclosure url="$enclosure" sparkle:version="2.0.0" sparkle:os="${Platform.isWindows ? 'windows' : 'macos'}"
sparkle:edSignature="${scenario == 'bad-signature' ? invalidSignature : signature}"
sparkle:installerArguments="$args" length="${installer.lengthSync()}" type="application/octet-stream" />
</item></channel></rss>''');
        }
      } else if (request.uri.path == '/update.$extension') {
        if (scenario == 'installer-403') {
          response.statusCode = 403;
        } else if (scenario == 'installer-404') {
          response.statusCode = 404;
        } else {
          response.headers.contentType = scenario == 'wrong-content-type'
              ? ContentType.text
              : ContentType(
                  'application',
                  Platform.isWindows ? 'x-msi' : 'zip',
                );
          response.contentLength = installer.lengthSync();
          await installer.openRead().pipe(response);
          return;
        }
      } else {
        response.statusCode = 404;
      }
      await response.close();
    }

    for (final server in servers) {
      server.listen(
        (request) => unawaited(serve(request)),
        onError: (Object error) {
          // An untrusted test certificate is expected to abort TLS negotiation.
          if (!tls || error is! HandshakeException) {
            if (!finished.isCompleted) finished.completeError(error);
          }
        },
      );
    }

    await autoUpdater.setFeedURL(
      '${scenario == 'feed-tls' ? secureOrigin! : origin}/appcast.xml',
    );
    await autoUpdater.setScheduledCheckInterval(3600);
    if (scenario == 'check-delayed') {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    // Match #60: initialize and check before runApp, without a first-frame wait.
    if (Platform.isWindows && !scenario.startsWith('check-')) {
      await autoUpdater.checkForUpdatesAndInstall();
    } else {
      await autoUpdater.checkForUpdates(
        inBackground: Platform.isMacOS && !scenario.startsWith('check-'),
      );
    }
    runApp(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: Text('Remaining issue reproduction')),
      ),
    );
    await finished.future.timeout(const Duration(seconds: 30));
    if (scenario == 'success' &&
        (!events.contains('downloaded') || !events.contains('shutdown'))) {
      throw StateError(
        'The installer did not finish preparing the signed update',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final expected = switch (scenario) {
      'feed-404' || 'installer-404' => 'HTTP 404',
      'installer-403' => 'HTTP 403',
      'feed-tls' || 'installer-tls' => 'TLS',
      'bad-signature' => Platform.isMacOS ? 'signed' : 'signature',
      'wrong-content-type' => 'extract',
      'success' || 'check-immediate' || 'check-delayed' => null,
      _ => throw ArgumentError.value(scenario),
    };
    record();
    if (expected == null
        ? nativeError != null
        : !(nativeError?.toLowerCase().contains(expected.toLowerCase()) ??
              false)) {
      throw StateError('Expected $expected, received $nativeError');
    }
    if (scenario.startsWith('installer-') || scenario == 'bad-signature') {
      if (!events.contains('available') ||
          (scenario != 'installer-tls' &&
              !requests.contains('/update.$extension'))) {
        throw StateError('Did not reach the offered update download');
      }
    }
    for (final server in servers) {
      await server.close(force: true);
    }
    exit(0);
  } catch (error, stack) {
    final expectedStartupError = env['UPDATER_EXPECT_STARTUP_ERROR'];
    if (expectedStartupError != null &&
        requests.isEmpty &&
        error.toString().contains(expectedStartupError)) {
      nativeError = error.toString();
      events.add('startup-error');
      record();
      exit(0);
    }
    record();
    stderr.writeln('$error\n$stack');
    exit(1);
  }
}
