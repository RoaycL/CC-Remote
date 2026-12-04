import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

bool _call(String symbol) => DynamicLibrary.process()
    .lookupFunction<Bool Function(), bool Function()>(symbol)();

/// The most recent check found an installed macOS daemon that needs a reload.
bool mdServiceNeedsReload() =>
    Platform.isMacOS && _call('md_service_needs_reload');

bool _reload() => _call('md_reload_services');

/// Prompts for macOS administrator credentials and waits for service IPC.
Future<bool> mdReloadServices() async =>
    Platform.isMacOS && await Isolate.run(_reload);
