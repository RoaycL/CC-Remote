extension MdLockCoreInputs on MdLockNative {
  Map<String, Object?> nativeInputs() => {
    'locked': MdLockNative.showing,
    'busy': _busy,
    'failed': _failed,
    'title': tr('已安全锁定'),
    'desc': tr('{0} 已锁定，解锁前无法在本机操作。远程连接服务仍在运行，不影响他人连接本机。', [mdAppName]),
    'unlock': tr('解锁'),
    'error': tr('解锁未成功，请重试'),
  };
}
