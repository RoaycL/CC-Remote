part of 'settings.dart';

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({this.title, this.description, required this.rows});

  final String? title;
  final String? description;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title case final title?)
            Padding(
              padding: const EdgeInsets.fromLTRB(3, 2, 3, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: MdText.title),
                  if (description case final description?)
                    Text(description, style: MdText.caption),
                ],
              ),
            ),
          DecoratedBox(
            decoration: mdCard(),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0)
                    const Divider(
                      height: 1,
                      indent: 13,
                      endIndent: 13,
                      color: MdColors.divider,
                    ),
                  rows[i],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsRow extends StatelessWidget {
  const _SettingsRow({
    required this.label,
    required this.control,
    this.description,
  });

  final String label;
  final String? description;
  final Widget control;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 34),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: MdText.item),
                  if (description case final description?)
                    Text(description, style: MdText.caption),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Align(alignment: Alignment.centerRight, child: control),
            ),
          ],
        ),
      ),
    );
  }
}

class _SettingsButton extends StatelessWidget {
  const _SettingsButton(this.label, this.onPressed, {this.tooltip});

  final String label;
  final VoidCallback? onPressed;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final button = TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        backgroundColor: MdColors.pillGrey,
        foregroundColor: MdColors.textPrimary,
        disabledBackgroundColor: MdColors.sidebarBg,
        disabledForegroundColor: MdColors.textMuted,
        minimumSize: const Size(54, 29),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
      child: Text(label, style: const TextStyle(fontSize: 12)),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

class _SettingsSwitch extends StatelessWidget {
  const _SettingsSwitch({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 34,
        child: Transform.scale(
          scale: 0.72,
          alignment: Alignment.centerRight,
          child: Switch(
            value: value,
            onChanged: onChanged,
            activeTrackColor: MdColors.accent,
            thumbColor: const WidgetStatePropertyAll(Colors.white),
          ),
        ),
      );
}

class _SettingsChoice extends StatelessWidget {
  const _SettingsChoice({
    required this.value,
    required this.choices,
    required this.onSelected,
  });

  final String value;
  final Map<String, String> choices;
  final ValueChanged<String>? onSelected;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
        enabled: onSelected != null,
        tooltip: choices[value],
        initialValue: value,
        onSelected: onSelected,
        itemBuilder: (_) => [
          for (final entry in choices.entries)
            CheckedPopupMenuItem(
              value: entry.key,
              checked: entry.key == value,
              child: Text(entry.value),
            ),
        ],
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: onSelected == null ? MdColors.sidebarBg : MdColors.pillGrey,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(9, 5, 6, 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    choices[value]!,
                    style: onSelected == null ? MdText.caption : MdText.body,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(Icons.unfold_more,
                    size: 15, color: MdColors.textMuted),
              ],
            ),
          ),
        ),
      );
}

class _PortDialog extends StatefulWidget {
  const _PortDialog({required this.initial});

  final String initial;

  @override
  State<_PortDialog> createState() => _PortDialogState();
}

class _PortDialogState extends State<_PortDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _apply() {
    final value = int.tryParse(_controller.text);
    if (value != null && value >= 1 && value <= 65535) {
      Navigator.of(context).pop(value.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final value = int.tryParse(_controller.text);
    return AlertDialog(
      title: const Text('直接 IP 访问端口'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: const InputDecoration(
          labelText: '端口（1–65535）',
          hintText: '21118',
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _apply(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed:
              value != null && value >= 1 && value <= 65535 ? _apply : null,
          child: const Text('应用'),
        ),
      ],
    );
  }
}
