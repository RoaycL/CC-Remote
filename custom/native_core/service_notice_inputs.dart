extension MdServiceReloadNative on MdServiceReload {
  Map<String, Object?> nativeInputs() => {
    'needed': _needed,
    'dismissed': _dismissed,
    'busy': _busy,
    'title': tr('后台服务需要更新'),
    'body': tr('刚安装了新版本，后台服务还在运行旧版本。更新后登录界面远控、设置同步等功能才会正常。需要输入一次电脑密码。'),
    'reload': tr('立即更新'),
    'reloading': tr('正在更新…'),
    'later': tr('稍后'),
  };
}
