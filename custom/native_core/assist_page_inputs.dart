Map<String, String> _nativeSetupLabels(MdSetupItem item) => {
      'title': item.title,
      'body': item.description,
      'action': item.actionLabel,
    };

Map<String, Object?> mdAssistNativeInputs(List<MdSetupItem> setup) => {
      'id': gFFI.serverModel.serverId.text,
      'method': MdSettings.instance.verifyMethod.name,
      'serviceStopped': mainGetBoolOptionSync(kOptionStopService),
      'serviceRequested': _MdAssistService.want,
      'setup': {
        'other': [
          for (final item in setup)
            if (item.nativeSetup == null)
              {'symbol': item.symbol, ..._nativeSetupLabels(item)},
        ],
        for (final item in setup)
          if (item.nativeSetup case final String kind)
            kind: _nativeSetupLabels(item),
      },
      'device': {
        'title': tr('本设备'),
        'allow': tr('允许他人远程协助'),
        'idLabel': tr('本设备 ID'),
        'methodLabel': tr('验证方式：'),
        'methods': [
          for (final method in MdVerifyMethod.values) _methodLabel(method)
        ],
        'show': tr('显示'),
        'hide': tr('隐藏'),
        'codeSettings': tr('验证码设置'),
        'refresh': tr('立即刷新'),
        'share': tr('复制并分享'),
        'change': tr('修改'),
        'copyId': tr('复制 ID'),
        'temporaryCaption': tr('每次远控结束后自动刷新'),
        'permanentCaption': tr('使用你设置的自定义验证码连接本机'),
      },
      'partner': {
        'title': tr('远控伙伴设备'),
        'subtitle': tr('输入对方的设备 ID，连接时再输入对方的验证码'),
        'label': tr('伙伴的设备 ID'),
        'placeholder': tr('请输入设备 ID'),
        'connect': tr('连接'),
      },
    };
