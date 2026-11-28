import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../sync/pairing_link.dart';
import '../sync/sync_service.dart';

Future<Future<void> Function()?> showSyncConnection(
  BuildContext context,
  SyncService sync,
  String deviceId, {
  bool firstDevice = false,
  String? link,
}) => showDialog<Future<void> Function()>(
  context: context,
  builder: (_) => _SyncConnectionDialog(
    sync: sync,
    deviceId: deviceId,
    firstDevice: firstDevice,
    initialLink: link,
  ),
);

class _SyncConnectionDialog extends StatefulWidget {
  const _SyncConnectionDialog({
    required this.sync,
    required this.deviceId,
    required this.firstDevice,
    this.initialLink,
  });

  final SyncService sync;
  final String deviceId;
  final bool firstDevice;
  final String? initialLink;

  @override
  State<_SyncConnectionDialog> createState() => _SyncConnectionDialogState();
}

class _SyncConnectionDialogState extends State<_SyncConnectionDialog> {
  late final _endpoint = TextEditingController(
    text: widget.sync.pairingEndpoint,
  );
  late final _value = TextEditingController(text: widget.initialLink);
  late final _name = TextEditingController(
    text: Platform.isAndroid ? '我的手机' : '我的电脑',
  );
  PairingLink? _link;
  String? _error;

  @override
  void initState() {
    super.initState();
    _readLink(_value.text);
  }

  void _readLink(String input) {
    try {
      _link = widget.firstDevice ? null : PairingLink.read(input);
      _error = null;
    } on FormatException catch (e) {
      _link = null;
      _error = e.message;
    }
  }

  void _accept() {
    if (_error != null) return;
    try {
      final destination = normalizeSyncEndpoint(
        _link?.endpoint ?? _endpoint.text,
      );
      final bound = widget.sync.boundEndpoint;
      if (bound != null && bound != destination) {
        throw FormatException('此学习记录已连接 $bound，请使用原服务的配对码');
      }
      final input = _link?.code ?? _value.text.trim();
      if (input.isEmpty) {
        throw FormatException(widget.firstDevice ? '请输入设备令牌' : '请输入配对码');
      }
      final name = _name.text.trim();
      final sync = widget.sync;
      final id = widget.deviceId;
      Navigator.pop<Future<void> Function()>(
        context,
        widget.firstDevice
            ? () => sync.connectFirstDevice(
                endpoint: destination,
                deviceId: id,
                token: input,
              )
            : () => sync.claimPairing(
                input,
                name,
                endpoint: destination,
                deviceId: id,
              ),
      );
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  void dispose() {
    _endpoint.dispose();
    _value.dispose();
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.firstDevice ? '连接首台设备' : '连接学习空间'),
    scrollable: true,
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.firstDevice) ...[
            const Text('在自托管服务中用下面的设备 ID 创建凭据，再填入设备令牌。'),
            const SizedBox(height: 8),
            SelectableText(widget.deviceId),
            const SizedBox(height: 12),
          ],
          if (_link == null)
            TextField(
              controller: _endpoint,
              keyboardType: TextInputType.url,
              autocorrect: false,
              enableSuggestions: false,
              readOnly: widget.sync.boundEndpoint != null,
              onChanged: (_) => setState(() => _readLink(_value.text)),
              decoration: const InputDecoration(labelText: 'HTTPS 同步地址'),
            )
          else
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('将连接到'),
              subtitle: Text(_link!.endpoint),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _value,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: widget.firstDevice,
            onChanged: (value) => setState(() => _readLink(value)),
            decoration: InputDecoration(
              labelText: widget.firstDevice ? '设备令牌' : '配对码或配对链接',
              errorText: _error,
              suffixIcon: widget.firstDevice
                  ? null
                  : IconButton(
                      tooltip: '粘贴',
                      icon: const Icon(Icons.content_paste),
                      onPressed: () async {
                        final data = await Clipboard.getData(
                          Clipboard.kTextPlain,
                        );
                        if (!mounted || data?.text == null) return;
                        _value.text = data!.text!;
                        setState(() => _readLink(_value.text));
                      },
                    ),
            ),
          ),
          if (!widget.firstDevice) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              decoration: const InputDecoration(labelText: '本设备名称'),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _accept,
        child: Text(widget.firstDevice ? '验证并连接' : '配对'),
      ),
    ],
  );
}
