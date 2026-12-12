extension<T extends StatefulWidget> on MdHomeShell<T> {
  void _reportNativeLock(Map<String, Object?> report) {
    if (!_nativePresentationEligible) return;
    final revision = (_nativeCoreLock ??= _MdNativePresentation()).report(
      report,
      'nativeCoreLock',
      MdLockNative.instance.nativeInputs(),
    );
    final cover = report['full'];
    if (cover is Map<String, Object?>) {
      cover['nativeCoreInputRevision'] = revision;
    }
  }

  Future<void> _onNativeLockAction(String? id, Object? event) async {
    final lock = MdLockNative.instance;
    if (id != 'unlock' ||
        !_nativePresentationEligible ||
        !shellOn ||
        event is! Map ||
        _nativeCoreLock?.accepts(event['revision'], lock.nativeInputs()) !=
            true) {
      return;
    }
    final pin = event['value'];
    await lock.onEvent(context, id, enteredPin: pin is String ? pin : null);
  }
}
