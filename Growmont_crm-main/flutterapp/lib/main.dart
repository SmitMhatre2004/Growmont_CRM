import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'firebase_options.dart';
import 'core/config/dev_config.dart';
import 'core/licenses/font_licenses.dart';
import 'core/providers.dart';
import 'core/router/app_router.dart';
import 'core/storage/app_paths.dart';
import 'core/theme/app_theme.dart';
import 'core/updater/update_notifier.dart';
import 'core/updater/update_prompt.dart';
import 'core/updater/update_service.dart';
import 'features/auth/auth_provider.dart';
import 'features/splash/splash_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerFontLicenses();

  // Decode the splash mark alongside Firebase init rather than after it, so
  // the first Flutter frame paints it immediately. The native launch screen
  // shows the same mark in the same spot; if Flutter had to decode it first
  // there would be a blank white frame between the two.
  final splashMarkReady = _precacheSplashMark();

  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );

    if (DevConfig.useFirebaseEmulator) {
      // Local-development path only; see dev_config.dart for the guards
      // that keep this unreachable from a release build. Must run before
      // anything touches Firestore or Auth.
      await _connectToEmulators();
    } else {
      // Enable offline persistence for Firestore
      FirebaseFirestore.instance.settings = const Settings(
        persistenceEnabled: true,
        cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
      );
    }
  } catch (e) {
    debugPrint('Firebase initialization note: $e');
  }

  if (DevConfig.emulatorSuppressed) {
    debugPrint(
      'USE_FIREBASE_EMULATOR was set but this is a release build - '
      'ignoring it and using the live Firebase project.',
    );
  }

  if (!kIsWeb &&
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    // Resolve the canonical, per-user app-data directory (via path_provider
    // — NOT the install folder, see AppPaths) before anything touches the
    // local database.
    final appDataDir = await AppPaths.directory;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // Defense-in-depth: sqflite_common_ffi's getDatabasesPath() otherwise
    // defaults to Directory.current (the install folder). This neutralizes
    // that default for any code that still calls getDatabasesPath()
    // directly, on top of LocalDatabase resolving its own path explicitly
    // via AppPaths.
    await databaseFactory.setDatabasesPath(appDataDir.path);
  }

  if (!kIsWeb && (Platform.isWindows || Platform.isAndroid)) {
    // Deliberately not awaited — startup must never block on a network
    // call. If it finds a newer release, UpdatePrompt (in GrowmontApp)
    // raises the update dialog once the splash is gone; the Profile ->
    // System tab's UpdateCard stays available for checking by hand.
    //
    // Both platforms resolve their own asset from the same GitHub release
    // (Growmont-Setup-<v>.exe / growmont-<v>.apk), so one published
    // release drives the update prompt on both. See ANDROID_RELEASE.md.
    UpdateNotifier.instance.checkForUpdate();
    UpdateService.deleteOldDownloads();
  }

  await splashMarkReady.timeout(
    const Duration(milliseconds: 300),
    onTimeout: () {},
  );

  runApp(const ProviderScope(child: GrowmontApp()));
}

/// Points Auth, Firestore and Storage at the local Firebase Emulator
/// Suite, so a development build never reads or writes the live project.
///
/// Firestore's on-disk persistence is left OFF here on purpose: the cache
/// is keyed by project, not by host, so a run that had previously talked
/// to production could otherwise serve real documents out of the cache
/// while "connected to the emulator". Emulator data is small and local, so
/// there is nothing to gain from caching it.
///
/// Nothing is wired up here for Functions, and nothing needs to be:
/// callables do not go through the `cloud_functions` plugin at all.
/// [CloudCallables.endpoint] speaks the callable protocol over plain HTTP
/// and already switches to `emulatorHost:functionsPort` whenever
/// [DevConfig.useFirebaseEmulator] is set, so the emulator is reached as
/// soon as it is running.
///
/// It does have to BE running: attendance is callable-only
/// (`CallableAttendanceService`), and `attendanceGetToday` is step 1 of the
/// mark flow, so on a device the fingerprint prompt is unreachable without
/// it. Start the suite with `functions` in the `--only` list, after
/// `npm install` under functions/. The same applies to account management
/// (create employee, change password, review).
Future<void> _connectToEmulators() async {
  final host = DevConfig.emulatorHost;

  FirebaseFirestore.instance.settings = Settings(
    persistenceEnabled: false,
    host: '$host:${DevConfig.firestorePort}',
    sslEnabled: false,
  );
  // [DevConfig.emulatorHost] is already right for each device. Automatic
  // mapping would turn a USB phone's 127.0.0.1 into 10.0.2.2.
  await FirebaseAuth.instance.useAuthEmulator(
    host,
    DevConfig.authPort,
    automaticHostMapping: false,
  );
  await FirebaseStorage.instance.useStorageEmulator(
    host,
    DevConfig.storagePort,
    automaticHostMapping: false,
  );

  debugPrint(
    'EMULATOR MODE: Auth :${DevConfig.authPort}, '
    'Firestore :${DevConfig.firestorePort}, '
    'Storage :${DevConfig.storagePort} on $host. '
    'The live Firebase project is NOT in use.',
  );
}

/// Resolves once the splash mark is decoded into the image cache. Never
/// throws: a missing/broken asset just means the splash paints it a frame
/// late, which must not block startup.
Future<void> _precacheSplashMark() {
  final completer = Completer<void>();
  final stream = const AssetImage(
    kSplashMarkAsset,
  ).resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  void done() {
    stream.removeListener(listener);
    if (!completer.isCompleted) completer.complete();
  }

  listener = ImageStreamListener(
    (_, _) => done(),
    onError: (_, _) => done(),
  );
  stream.addListener(listener);
  return completer.future;
}

class GrowmontApp extends ConsumerWidget {
  const GrowmontApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    final auth = ref.watch(authProvider);
    // Keeps syncEngineProvider alive for the app's lifetime so SyncEngine
    // starts/stops as the signed-in user changes — see providers.dart.
    ref.watch(syncEngineProvider);
    // Same lifetime rule: schedules reminder notifications on Android/iOS.
    ref.watch(reminderNotificationsProvider);

    return MaterialApp.router(
      title: 'Growmont CRM',
      theme: AppTheme.light,
      routerConfig: router,
      debugShowCheckedModeBanner: false,
      builder: (context, child) {
        return UpdatePrompt(
          navigatorKey: router.routerDelegate.navigatorKey,
          enabled: !auth.isLoading,
          deferWhile: SplashGate.isShowing,
          child: SplashGate(
            isAuthenticated: auth.isAuthenticated,
            child: auth.isLoading
                ? const Scaffold(body: Center(child: CircularProgressIndicator()))
                : child ?? const SizedBox.shrink(),
          ),
        );
      },
    );
  }
}
