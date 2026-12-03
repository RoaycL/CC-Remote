// "Remote assistance": this device's ID + one-time code, and connect-to-partner.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:provider/provider.dart';

import '../connect.dart';
import '../theme.dart';
import '../widgets/setup_cards.dart';
import '../i18n/i18n.dart';

class AssistPage extends StatelessWidget {
  const AssistPage({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(40, 28, 40, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: MdSizes.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SetupCards(),
              ChangeNotifierProvider.value(
                value: gFFI.serverModel,
                child: const _ThisDeviceCard(),
              ),
              const SizedBox(height: 18),
              const _PartnerCard(),
            ],
          ),
        ),
      ),
    );
  }
}

class _ThisDeviceCard extends StatefulWidget {
  const _ThisDeviceCard();

  @override
  State<_ThisDeviceCard> createState() => _ThisDeviceCardState();
}

class _ThisDeviceCardState extends State<_ThisDeviceCard> {
  bool _showCode = true;
  bool _serviceOn = true;

  @override
  void initState() {
    super.initState();
    _loadService();
  }

  Future<void> _loadService() async {
    final v = await bind.mainGetOption(key: kOptionStopService);
    if (mounted) setState(() => _serviceOn = v != 'Y');
  }

  Future<void> _toggleService(bool on) async {
    setState(() => _serviceOn = on);
    await gFFI.serverModel.toggleService();
    await _loadService();
  }

  @override
  Widget build(BuildContext context) {
    final model = context.watch<ServerModel>();
    final id = model.serverId.text;
    final code = model.serverPasswd.text;
    final shownCode = _showCode ? code : '••••••';
    return Container(
      decoration: mdCard(),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(tr('本设备'), style: MdText.h2),
              const Spacer(),
              Text(tr('允许他人远程协助'), style: MdText.caption),
              const SizedBox(width: 8),
              Transform.scale(
                scale: 0.75,
                child: Switch(
                  value: _serviceOn,
                  thumbColor: const WidgetStatePropertyAll(Colors.white),
                  activeTrackColor: MdColors.accent,
                  onChanged: _toggleService,
                ),
              ),
            ],
          ),
          const Divider(height: 24, color: MdColors.cardBorder),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 4,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tr('本设备 ID'), style: MdText.caption),
                    const SizedBox(height: 6),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SelectableText(id, style: MdText.big),
                    ),
                  ],
                ),
              ),
              Expanded(
                flex: 6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tr('一次性验证码'), style: MdText.caption),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Text(shownCode, softWrap: false, style: MdText.big),
                        const SizedBox(width: 8),
                        _IconBtn(
                          icon: _showCode
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          tooltip: _showCode ? tr('隐藏') : tr('显示'),
                          onTap: () => setState(() => _showCode = !_showCode),
                        ),
                        _IconBtn(
                          icon: Icons.refresh_rounded,
                          tooltip: tr('刷新验证码'),
                          onTap: () => bind.mainUpdateTemporaryPassword(),
                        ),
                        const SizedBox(width: 4),
                        _SmallButton(
                          label: tr('复制并分享'),
                          onTap: () {
                            Clipboard.setData(ClipboardData(
                                text: tr('设备 ID：{0}\n验证码：{1}', [id, code])));
                            showToast(tr('已复制'));
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(tr('每次远控结束后自动刷新'), style: MdText.caption),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PartnerCard extends StatefulWidget {
  const _PartnerCard();

  @override
  State<_PartnerCard> createState() => _PartnerCardState();
}

class _PartnerCardState extends State<_PartnerCard> {
  final _ctrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _connect() {
    final id = _ctrl.text.replaceAll(' ', '');
    if (id.isEmpty) return;
    mdConnect(context, id);
  }

  @override
  Widget build(BuildContext context) {
    final can = _ctrl.text.trim().isNotEmpty;
    return Container(
      decoration: mdCard(),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('远控伙伴设备'), style: MdText.h2),
          const SizedBox(height: 4),
          Text(tr('输入对方的设备 ID，连接时再输入对方的验证码'), style: MdText.caption),
          const Divider(height: 24, color: MdColors.cardBorder),
          Text(tr('伙伴的设备 ID'), style: MdText.caption),
          const SizedBox(height: 8),
          Row(
            children: [
              SizedBox(
                width: 220,
                height: 34,
                child: TextField(
                  controller: _ctrl,
                  onSubmitted: (_) => _connect(),
                  style: MdText.body,
                  decoration: InputDecoration(
                    hintText: tr('请输入设备 ID'),
                    hintStyle: MdText.itemDim.copyWith(fontSize: 13),
                    isDense: true,
                    filled: true,
                    fillColor: Colors.white,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: MdColors.cardBorder)),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide:
                            const BorderSide(color: MdColors.cardBorder)),
                    focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: MdColors.accent)),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(
                    minWidth: 96, minHeight: 34, maxHeight: 34),
                child: ElevatedButton(
                  onPressed: can ? _connect : null,
                  style: ElevatedButton.styleFrom(
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    backgroundColor: MdColors.accent,
                    disabledBackgroundColor: MdColors.pillGrey,
                    foregroundColor: Colors.white,
                    disabledForegroundColor: MdColors.textTertiary,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6)),
                  ),
                  child: Text(tr('连接')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _IconBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _IconBtn(
      {required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 17, color: MdColors.textSecondary),
        ),
      ),
    );
  }
}

class _SmallButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _SmallButton({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(5),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: MdColors.pillGrey,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(label,
            style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: MdColors.textPrimary)),
      ),
    );
  }
}
