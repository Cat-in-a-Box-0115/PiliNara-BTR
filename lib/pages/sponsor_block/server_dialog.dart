import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/sponsor_block_client.dart';
import 'package:PiliPlus/http/sponsor_block_servers.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 从社区列表里选空降服务器，或填写自定义地址。
class SponsorBlockServerDialog extends StatefulWidget {
  const SponsorBlockServerDialog({super.key, required this.current});

  final String current;

  static const customValue = 'custom';

  @override
  State<SponsorBlockServerDialog> createState() =>
      _SponsorBlockServerDialogState();
}

class _SponsorBlockServerDialogState extends State<SponsorBlockServerDialog> {
  late final TextEditingController _custom;
  late String _selected;
  bool _customEdited = false;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    final current = SponsorBlockServers.normalize(widget.current);
    final known =
        current != null &&
        SponsorBlockClient.servers.any((server) => server.url == current);
    if (known) {
      _selected = current;
      _custom = TextEditingController();
    } else {
      _selected = SponsorBlockServerDialog.customValue;
      _custom = TextEditingController(text: widget.current);
    }
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    await SponsorBlockClient.ensureLoaded();
    if (!mounted) return;
    setState(_reconcile);
    await _reload(manual: false);
  }

  @override
  void dispose() {
    _custom.dispose();
    super.dispose();
  }

  void _reconcile() {
    final servers = SponsorBlockClient.servers;
    if (_selected != SponsorBlockServerDialog.customValue) {
      if (!servers.any((server) => server.url == _selected)) {
        _custom.text = _selected;
        _selected = SponsorBlockServerDialog.customValue;
      }
      return;
    }
    if (_customEdited) return;
    final typed = SponsorBlockServers.normalize(_custom.text);
    if (typed != null && servers.any((server) => server.url == typed)) {
      _selected = typed;
    }
  }

  Future<void> _reload({required bool manual}) async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    final ok = await SponsorBlockClient.refresh();
    if (!mounted) return;
    setState(() {
      _refreshing = false;
      _reconcile();
    });
    if (!manual) return;
    if (ok) {
      SmartDialog.showToast('已更新 ${SponsorBlockClient.servers.length} 个服务器');
    } else if (SponsorBlockClient.servers.isEmpty) {
      SmartDialog.showToast('服务器列表更新失败');
    } else {
      SmartDialog.showToast('服务器列表更新失败，继续使用本地列表');
    }
  }

  void _submit() {
    if (_selected == SponsorBlockServerDialog.customValue) {
      final url = SponsorBlockServers.normalize(_custom.text);
      if (url == null) {
        SmartDialog.showToast('请输入有效的 http(s) 地址');
        return;
      }
      Navigator.pop(context, url);
      return;
    }
    Navigator.pop(context, _selected);
  }

  String get _footer {
    final count = SponsorBlockClient.servers.length;
    if (_refreshing && count == 0) return '正在读取列表…';
    if (count == 0) return '暂无服务器列表';
    final updated = SponsorBlockClient.list.updatedAt;
    final when = (updated == null || updated.isEmpty) ? '' : ' · $updated';
    return '${SponsorBlockClient.sourceLabel}$when · $count 个';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final subStyle = TextStyle(
      fontSize: 12,
      color: theme.colorScheme.outline,
    );
    final viewHeight = MediaQuery.sizeOf(context).height;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final bodyHeight = ((viewHeight - keyboard) * 0.52).clamp(220.0, 480.0);
    final servers = SponsorBlockClient.servers;

    return AlertDialog(
      clipBehavior: Clip.hardEdge,
      title: Row(
        children: [
          const Expanded(
            child: Text('服务器地址', style: TextStyle(fontSize: 15)),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            tooltip: '刷新列表',
            onPressed: _refreshing ? null : () => _reload(manual: true),
            icon: _refreshing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.symmetric(vertical: 8),
      content: SizedBox(
        width: double.maxFinite,
        height: bodyHeight,
        child: Column(
          children: [
            Expanded(
              child: RadioGroup<String>(
                groupValue: _selected,
                onChanged: (value) {
                  if (value == null) return;
                  setState(() => _selected = value);
                },
                child: ListView(
                  children: [
                    for (final server in servers)
                      RadioListTile<String>(
                        dense: true,
                        value: server.url,
                        title: Text(
                          server.url,
                          style: const TextStyle(fontSize: 13),
                        ),
                        subtitle: Text(server.summary, style: subStyle),
                      ),
                    RadioListTile<String>(
                      dense: true,
                      value: SponsorBlockServerDialog.customValue,
                      title: const Text(
                        '自定义地址',
                        style: TextStyle(fontSize: 14),
                      ),
                      subtitle: Text('手动填写服务器 URL', style: subStyle),
                    ),
                    if (_selected == SponsorBlockServerDialog.customValue)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                        child: TextField(
                          controller: _custom,
                          autofocus: true,
                          keyboardType: TextInputType.url,
                          textInputAction: TextInputAction.done,
                          onChanged: (_) => _customEdited = true,
                          onSubmitted: (_) => _submit(),
                          decoration: const InputDecoration(
                            isDense: true,
                            hintText: 'https://',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(_footer, style: subStyle),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () =>
              Navigator.pop(context, HttpString.sponsorBlockBaseUrl),
          child: const Text('内置默认'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            '取消',
            style: TextStyle(color: theme.colorScheme.outline),
          ),
        ),
        TextButton(
          onPressed: _submit,
          child: const Text('确定'),
        ),
      ],
    );
  }
}
