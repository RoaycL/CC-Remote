// 端口映射 window body in UU's layout: the device name with its connection
// state, then a 映射列表 card (名称 / 本地端口 / 目标地址 / 目标端口 /
// 映射状态 / 操作) with an empty state and an 添加 dialog.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show SessionID;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

import '../i18n/i18n.dart';
import '../native/md_sheet.dart';
import '../remote/session_state.dart' show myDeskDeviceName;
import '../theme.dart';
import '../widgets/md_dialog.dart';

const _kNames = 'mydesk-port-forward-names';
const _border = Color(0xFFE4E4E4);
const _pageBg = Color(0xFFF2F4F8);

class _Rule {
  _Rule(this.localPort, this.host, this.remotePort);
  final int localPort;
  final String host;
  final int remotePort;
}

class MdPortForwardRefresh extends InheritedNotifier<ValueNotifier<int>> {
  const MdPortForwardRefresh(
      {super.key, required super.notifier, required super.child});
}

class MdPortForwardView extends StatefulWidget {
  const MdPortForwardView({super.key, required this.ffi, required this.id});

  final FFI ffi;
  final String id;

  @override
  State<MdPortForwardView> createState() => _MdPortForwardViewState();
}

class _MdPortForwardViewState extends State<MdPortForwardView> {
  List<_Rule> _rules = [];
  Map<String, String> _names = {};
  String? _editError;

  @override
  void initState() {
    super.initState();
    // Only the remote / camera windows register the connection type; without
    // this, find() threw and the whole page rendered as a grey error box.
    ConnectionTypeState.init(widget.id);
    final model = widget.ffi.ffiModel;
    if (model.secure != null && model.direct != null) {
      final type = ConnectionTypeState.find(widget.id);
      type.setSecure(model.secure!);
      type.setDirect(model.direct!);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    context.dependOnInheritedWidgetOfExactType<MdPortForwardRefresh>();
    _reload();
  }

  ({List<_Rule> rules, Map<String, String>? names})? _readConfig() {
    try {
      final config = jsonDecode(bind.mainGetPeerSync(id: widget.id));
      final rules = [
        for (final e in (config['port_forwards'] as List? ?? const []))
          _Rule(e[0] as int, e[1] as String, e[2] as int),
      ];
      final options = config['options'] as Map?;
      return (rules: rules, names: _readNames(options?[_kNames]));
    } catch (_) {
      return null;
    }
  }

  Map<String, String>? _readNames(Object? raw) {
    if (raw == null || raw == '') return {};
    try {
      return Map<String, String>.from(jsonDecode(raw as String));
    } catch (_) {
      return null;
    }
  }

  void _reload() {
    final current = _readConfig();
    if (current == null) return;
    _rules = current.rules;
    _names = current.names ?? {};
  }

  bool _isCurrentSession(SessionID sessionId) =>
      mounted && widget.ffi.sessionId == sessionId;

  Future<void> _edit(SessionID sessionId, String op, _Rule rule,
      {String? name}) async {
    if (!_isCurrentSession(sessionId)) return;
    final failed = tr('操作失败');
    String? error = failed;
    try {
      if (!widget.ffi.closed) {
        final command = jsonEncode({
          'sessionId': sessionId.toString(),
          'op': op,
          'localPort': rule.localPort,
          'remoteHost': rule.host,
          'remotePort': rule.remotePort,
          if (name != null) 'name': name,
        });
        final reply = await bind.mainGetCommon(
            key: 'md-native-port-forward-session:$command');
        error = switch (jsonDecode(reply)) {
          {'ok': true} => null,
          {'error': 'duplicate' || 'bind'} => tr('本地端口已被占用'),
          _ => failed,
        };
      }
    } catch (_) {
      error = failed;
    }
    if (!_isCurrentSession(sessionId)) return;
    setState(() {
      _editError = error;
      _reload();
    });
  }

  Future<void> _add() async {
    final sessionId = widget.ffi.sessionId;
    final taken = {for (final r in _rules) r.localPort};
    (String, _Rule)? rule;
    // macOS: a native sheet on this window.
    String? error;
    final native = await MdSheet.show(
      build: () => {
        'title': tr('添加映射规则'),
        'width': 420,
        'groups': [
          {
            'rows': [
              for (final (id, label, hint, value) in [
                ('name', tr('名称'), tr('选填'), ''),
                ('local', tr('本地端口'), '8080', ''),
                ('host', tr('目标地址'), 'localhost', 'localhost'),
                ('remote', tr('目标端口'), '80', ''),
              ])
                {
                  't': 'field',
                  'id': id,
                  'label': label,
                  'placeholder': hint,
                  'value': value,
                  'rev': '0',
                },
            ],
          },
        ],
        if (error != null) 'error': error,
        'buttons': [
          {'id': 'cancel', 'label': tr('取消'), 'cancel': true},
          {'id': 'ok', 'label': tr('确定'), 'primary': true},
        ],
      },
      onEvent: (sheet, id, value) {
        if (id == 'cancel') {
          rule = null;
          sheet.close();
          return;
        }
        if (id != 'ok') return;
        final r = _parseRule(
            mdSheetField(value, 'name'),
            mdSheetField(value, 'local'),
            mdSheetField(value, 'host'),
            mdSheetField(value, 'remote'),
            taken);
        if (r.$1 != null) {
          error = r.$1;
          return sheet.refresh();
        }
        rule = r.$2;
        sheet.close();
      },
    );
    if (!native && _isCurrentSession(sessionId)) {
      rule = await showMdDialog<(String, _Rule)>(
        context,
        builder: (_) => _AddRuleDialog(taken: taken),
      );
    }
    final added = rule;
    if (added != null) {
      await _edit(sessionId, 'create', added.$2, name: added.$1);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessionId = widget.ffi.sessionId;
    return ColoredBox(
      color: _pageBg,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 18, 24, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Flexible(
                child: Text(
                  myDeskDeviceName(widget.id, widget.ffi),
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                      color: MdColors.textPrimary),
                ),
              ),
              const SizedBox(width: 12),
              Obx(() {
                final ok = ConnectionTypeState.find(widget.id).isValid();
                return Row(mainAxisSize: MainAxisSize.min, children: [
                  CircleAvatar(
                      radius: 4,
                      backgroundColor:
                          ok ? const Color(0xFF1FC479) : MdColors.textMuted),
                  const SizedBox(width: 6),
                  Text(ok ? tr('已连接') : tr('就绪'),
                      style: const TextStyle(
                          fontSize: 13, color: MdColors.textSecondary)),
                ]);
              }),
              const Spacer(),
              if (_rules.isNotEmpty)
                MdButton(
                  label: tr('添加'),
                  icon: Icons.add,
                  kind: MdButtonKind.primary,
                  onTap: _add,
                ),
            ]),
            const SizedBox(height: 18),
            if (_editError case final error?)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(error,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFFF9FAFC),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: _border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                      child: Text(tr('映射列表'),
                          style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: MdColors.textPrimary)),
                    ),
                    const Divider(height: 1, thickness: 1, color: _border),
                    _row([
                      tr('名称'),
                      tr('本地端口'),
                      tr('目标地址'),
                      tr('目标端口'),
                      tr('映射状态'),
                      tr('操作'),
                    ], header: true),
                    Expanded(
                      child: _rules.isEmpty
                          ? _empty()
                          : ListView(children: [
                              for (final rule in _rules)
                                _row(
                                  [
                                    _names['${rule.localPort}'] ??
                                        '${rule.host}:${rule.remotePort}',
                                    '${rule.localPort}',
                                    rule.host,
                                    '${rule.remotePort}',
                                    tr('映射中'),
                                  ],
                                  action: _RemoveLink(
                                    onTap: () =>
                                        _edit(sessionId, 'delete', rule),
                                  ),
                                ),
                            ]),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static const _flex = [5, 3, 4, 3, 3, 2];

  Widget _row(List<String> cells, {bool header = false, Widget? action}) {
    final style = TextStyle(
      fontSize: 13,
      color: header ? MdColors.textSecondary : MdColors.textPrimary,
    );
    return Container(
      height: header ? 30 : 40,
      decoration: header
          ? null
          : const BoxDecoration(
              border: Border(bottom: BorderSide(color: Color(0xFFEFEFEF)))),
      child: Row(children: [
        for (var i = 0; i < _flex.length; i++)
          Expanded(
            flex: _flex[i],
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: header && i > 0
                  ? const BoxDecoration(
                      border: Border(left: BorderSide(color: _border)))
                  : null,
              alignment: Alignment.centerLeft,
              child: i < cells.length
                  ? Text(
                      cells[i],
                      overflow: TextOverflow.ellipsis,
                      style: !header && i == 4
                          ? style.copyWith(color: const Color(0xFF1FC479))
                          : style,
                    )
                  : (action ?? const SizedBox.shrink()),
            ),
          ),
      ]),
    );
  }

  Widget _empty() => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.inventory_2_outlined,
              size: 56, color: MdColors.accent.mdAlpha(0.35)),
          const SizedBox(height: 10),
          Text(tr('暂无映射规则'),
              style:
                  const TextStyle(fontSize: 13, color: MdColors.textSecondary)),
          const SizedBox(height: 10),
          SizedBox(
            width: 108,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(108, 28),
                foregroundColor: MdColors.textPrimary,
                side: const BorderSide(color: Color(0xFFD0D0D0)),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4)),
              ),
              onPressed: _add,
              child: Text(tr('添加'), style: const TextStyle(fontSize: 13)),
            ),
          ),
        ]),
      );
}

class _RemoveLink extends StatelessWidget {
  const _RemoveLink({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        child: Text(tr('删除'),
            style: const TextStyle(fontSize: 13, color: MdColors.accent)),
      );
}

int? _port(String text) {
  final v = int.tryParse(text.trim());
  return v != null && v > 0 && v < 65536 ? v : null;
}

/// Checks a new rule: (error, null) or (null, (name, rule)).
(String?, (String, _Rule)?) _parseRule(String name, String localText,
    String hostText, String remoteText, Set<int> taken) {
  final local = _port(localText);
  final remote = _port(remoteText);
  final host = hostText.trim().isEmpty ? 'localhost' : hostText.trim();
  final error = local == null || remote == null
      ? tr('请输入 1-65535 之间的端口')
      : taken.contains(local)
          ? tr('本地端口已被占用')
          : host.contains(RegExp(r'\s')) || host.length > 255
              ? tr('目标地址格式不正确')
              : null;
  if (error != null) return (error, null);
  final trimmed = name.trim();
  return (
    null,
    (trimmed.characters.take(64).toString(), _Rule(local!, host, remote!))
  );
}

class _AddRuleDialog extends StatefulWidget {
  const _AddRuleDialog({required this.taken});
  final Set<int> taken;

  @override
  State<_AddRuleDialog> createState() => _AddRuleDialogState();
}

class _AddRuleDialogState extends State<_AddRuleDialog> {
  final _name = TextEditingController();
  final _local = TextEditingController();
  final _host = TextEditingController(text: 'localhost');
  final _remote = TextEditingController();
  String? _error;

  @override
  void dispose() {
    for (final c in [_name, _local, _host, _remote]) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    final r = _parseRule(
        _name.text, _local.text, _host.text, _remote.text, widget.taken);
    if (r.$1 != null) {
      setState(() => _error = r.$1);
      return;
    }
    Navigator.of(context).pop(r.$2);
  }

  Widget _field(String label, TextEditingController c,
      {bool port = false, String? hint}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(children: [
        SizedBox(
          width: 72,
          child: Text(label,
              style:
                  const TextStyle(fontSize: 13, color: MdColors.textSecondary)),
        ),
        Expanded(
          child: SizedBox(
            height: 32,
            child: TextField(
              controller: c,
              style: const TextStyle(fontSize: 13),
              inputFormatters: port
                  ? [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(5)
                    ]
                  : [LengthLimitingTextInputFormatter(port ? 5 : 64)],
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                hintText: hint,
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                    borderSide: const BorderSide(color: Color(0xFFD9D9D9))),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(4),
                    borderSide: const BorderSide(color: Color(0xFFD9D9D9))),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MdDialogFrame(
      title: tr('添加映射规则'),
      width: 400,
      actions: [
        MdButton(label: tr('取消'), onTap: () => Navigator.of(context).pop()),
        MdButton(label: tr('确定'), kind: MdButtonKind.primary, onTap: _submit),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field(tr('名称'), _name, hint: tr('选填')),
          _field(tr('本地端口'), _local, port: true, hint: '8080'),
          _field(tr('目标地址'), _host),
          _field(tr('目标端口'), _remote, port: true, hint: '80'),
          if (_error != null)
            Text(_error!,
                style: const TextStyle(fontSize: 12, color: Color(0xFFE63E2A))),
        ],
      ),
    );
  }
}
