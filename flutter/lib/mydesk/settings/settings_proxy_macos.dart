import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show translate;

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';

typedef MdProxySave = Future<String> Function(
    String proxy, String username, String password);

const _width = 400.0;
const _fields = [
  ('proxy', 'Server'),
  ('username', 'Username'),
  ('password', 'Password')
];

Future<void> showMdMacProxy(BuildContext context, List<String> socks,
    {required bool parentSettings,
    required int maxPasswordLength,
    required MdProxySave save}) async {
  if (!context.mounted || MdSheet.busy) return;
  if (!parentSettings) {
    if (ModalRoute.of(context)?.isCurrent == false) return;
    await showDialog<void>(
      context: context,
      useRootNavigator: false,
      builder: (_) => _ProxyDialog(socks, maxPasswordLength, save),
    );
    return;
  }

  var busy = false;
  String? error;
  await MdSheet.show(
    replaceExisting: false,
    waitForEventOnClose: true,
    build: () => {
      'parent': 'settings',
      'title': translate('Socks5/Http(s) Proxy'),
      'width': _width,
      'fitParent': true,
      'opaqueSurface': true,
      'groups': [
        {
          'footer': translate('default_proxy_tip'),
          'rows': [
            for (final (i, (id, label)) in _fields.indexed)
              {
                't': 'field',
                'id': id,
                'label': translate(label),
                'value': socks[i],
                'rev': '0',
                'enabled': !busy,
                if (id == 'password') ...{
                  'secure': true,
                  'maxLength': maxPasswordLength,
                },
              },
          ],
        },
      ],
      'busy': busy,
      if (error != null) 'error': error,
      'buttons': [
        {'id': 'cancel', 'label': tr('取消'), 'cancel': true, 'enabled': !busy},
        {'id': 'save', 'label': tr('保存'), 'primary': true, 'enabled': !busy},
      ],
    },
    onEvent: (sheet, id, value) async {
      if (id == 'cancel') return sheet.close();
      if (id != 'save') return;
      busy = true;
      error = null;
      sheet.refresh();
      try {
        final result = await save(
          mdSheetField(value, 'proxy').trim(),
          mdSheetField(value, 'username').trim(),
          mdSheetField(value, 'password').trim(),
        );
        if (result.isEmpty) return sheet.close();
        error = result;
      } catch (_) {
        error = tr('设置保存失败，请重试。');
      } finally {
        busy = false;
        sheet.refresh();
      }
    },
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog(this.socks, this.maxPasswordLength, this.save);

  final List<String> socks;
  final int maxPasswordLength;
  final MdProxySave save;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _fieldsText =
      widget.socks.map((text) => TextEditingController(text: text)).toList();
  bool _busy = false;
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    for (final field in _fieldsText) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String error;
    try {
      error = await widget.save(_fieldsText[0].text.trim(),
          _fieldsText[1].text.trim(), _fieldsText[2].text.trim());
    } catch (_) {
      error = tr('设置保存失败，请重试。');
    }
    if (!mounted) return;
    if (error.isEmpty && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = error.isEmpty ? null : error;
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        backgroundColor: Theme.of(context).colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(16),
        contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
        scrollable: true,
        title: Text(translate('Socks5/Http(s) Proxy')),
        content: SizedBox(
          width: _width - 48,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (i, (id, label)) in _fields.indexed)
                TextField(
                  controller: _fieldsText[i],
                  autofocus: i == 0,
                  enabled: !_busy,
                  obscureText: id == 'password' && _obscure,
                  maxLength: id == 'password' ? widget.maxPasswordLength : null,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    labelText: translate(label),
                    helperText: i == 0 ? translate('default_proxy_tip') : null,
                    helperMaxLines: 3,
                    errorText: i == 0 ? _error : null,
                    errorMaxLines: 3,
                    suffixIcon: id == 'password'
                        ? IconButton(
                            onPressed: () =>
                                setState(() => _obscure = !_obscure),
                            icon: Icon(_obscure
                                ? Icons.visibility_off
                                : Icons.visibility))
                        : null,
                  ),
                ),
              if (_busy) const LinearProgressIndicator(),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: Text(translate('Cancel')),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(translate('OK')),
          ),
        ],
      ),
    );
  }
}
