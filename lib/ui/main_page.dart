import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../app_info.dart';
import '../helpers/file_helper.dart';
import '../helpers/photo_library_helper.dart';
import '../managers/backup_manager.dart';
import '../managers/restore_manager.dart';
import '../managers/record_store.dart';
import '../services/debug_bridge_config.dart';
import '../services/log_service.dart';
import '../services/qr_scanner.dart';
import '../services/server_client.dart';
import '../services/server_config.dart';
import 'compare_page.dart';
import 'effect_scan_page.dart';
import 'live_debug_page.dart';
import 'logs_page.dart';
import 'pick_assets_page.dart';
import 'verify_page.dart';

/// 主界面
class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  final BackupManager _backupManager = BackupManager();
  final RestoreManager _restoreManager = RestoreManager();

  // 服务器配置
  final TextEditingController _addressController = TextEditingController();
  final TextEditingController _tokenController = TextEditingController();
  final TextEditingController _limitController = TextEditingController();
  ServerConfig _config = ServerConfig.empty;
  bool _testing = false;
  bool _scanning = false;
  bool _connectionOk = false;
  String? _connectionHint;

  // 运行状态
  String _statusText = '就绪';
  double _progress = 0;
  int _completed = 0;
  int _total = 0;
  int _uploadedBytes = 0;
  bool _isOperating = false;

  // 日志
  final List<String> _logs = [];
  final ScrollController _logScrollController = ScrollController();

  // 备份统计
  int _backedCount = 0;

  StreamSubscription? _backupSubscription;
  StreamSubscription? _restoreSubscription;

  @override
  void initState() {
    super.initState();
    _loadConfig();
    _loadStats();
  }

  @override
  void dispose() {
    _backupSubscription?.cancel();
    _restoreSubscription?.cancel();
    _addressController.dispose();
    _tokenController.dispose();
    _limitController.dispose();
    _logScrollController.dispose();
    super.dispose();
  }

  Future<void> _loadConfig() async {
    final config = await ServerConfig.load();
    if (!mounted) return;
    // 日志服务需要 client 才能上传日志；配置读出来就能构造了。
    // 用户在下方改变地址时也会重新构造并重新绑定（见 _saveConfig）。
    LogService.instance.attachClient(ServerClient(config));
    setState(() {
      _config = config;
      if (config.isConfigured) {
        _addressController.text = config.displayAddress;
        _tokenController.text = config.token;
      }
      if (config.backupLimit > 0) {
        _limitController.text = config.backupLimit.toString();
      }
    });
  }

  /// 读取「本次最多备份」输入框，非法或留空按 0（不限制）处理
  int _parseLimit() {
    final value = int.tryParse(_limitController.text.trim()) ?? 0;
    return value < 0 ? 0 : value;
  }

  Future<void> _loadStats() async {
    try {
      final stats = await _backupManager.getBackupStats();
      if (mounted) {
        setState(() {
          _backedCount = stats['total'] ?? 0;
        });
      }
    } catch (e) {
      _addLog('加载统计信息失败: $e');
    }
  }

  void _addLog(String message) {
    if (!mounted) return;
    final now = DateTime.now();
    final time =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    setState(() {
      _logs.insert(0, '[$time] $message');
      if (_logs.length > 500) {
        _logs.removeLast();
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logScrollController.hasClients) {
        _logScrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  /// 生成诊断报告：App 版本 + 本机记录状态 + 完整操作日志
  ///
  /// 排查问题时靠这个定位 —— 侧载没有版本提示，日志也只有手机上看得见，
  /// 把它送到电脑上（或粘贴出来）就能精确定位是版本问题还是逻辑问题。
  Future<String> _buildDiagnostics() async {
    final sb = StringBuffer();
    sb.writeln('=== PhotoBackup 诊断报告 ===');
    sb.writeln('生成时间: ${DateTime.now().toString()}');
    sb.writeln('App 版本: ${AppInfo.diagnostics}');
    sb.writeln('服务器: ${_config.isConfigured ? _config.baseUrl : '未配置'}');
    sb.writeln('本次上限: ${_parseLimit() == 0 ? '不限制' : '${_parseLimit()} 个'}');

    // 本机记录状态：判断「沙盒是否丢过」的关键。
    // records 提到 try 外——下面「电脑清单概况」还要用它做对照。
    var localRecordCount = 0;
    try {
      final store = RecordStore();
      final records = await store.loadAllRecords();
      localRecordCount = records.length;
      final file = await FileHelper.getRecordsFile();
      final exists = await file.exists();
      final size = exists ? await file.length() : 0;
      var modified = '不存在';
      if (exists) {
        modified = (await file.lastModified()).toString();
      }
      sb.writeln('--- 本机备份记录 ---');
      sb.writeln('记录条数: ${records.length}');
      sb.writeln('记录文件: ${exists ? '${file.path}' : '尚未创建'}');
      sb.writeln('文件大小: $size 字节');
      sb.writeln('最后修改: $modified');
      if (records.isNotEmpty) {
        final withPrints = records
            .where((r) => r.pixelWidth != null && r.pixelHeight != null)
            .length;
        sb.writeln('含像素宽高的记录: $withPrints / ${records.length}'
            '${withPrints == 0 ? '  ← 旧版 App 写的记录（无宽高，指纹会退化）' : ''}');
        final inferredLive =
            records.where((r) => r.mediaType == 'live_photo').length;
        sb.writeln('其中实况照片: $inferredLive');
      }
    } catch (e) {
      sb.writeln('读取本机记录失败: $e');
    }

    sb.writeln('--- 操作日志（最新在上，共 ${_logs.length} 条）---');
    for (final line in _logs) {
      sb.writeln(line);
    }

    // LogService 的结构化日志（含 WARN / ERROR）。
    // 上面的「操作日志」只是备份/恢复进度条上的文案，**不含告警** ——
    // 2026-12-13 就因此漏看了一条「恢复后状态与备份不一致」的 WARN，
    // 排查时多绕了一圈。诊断报告必须把告警也带上。
    try {
      final recent = LogService.instance.recentEntries;
      if (recent.isNotEmpty) {
        sb.writeln('--- 系统日志（含告警，共 ${recent.length} 条，最新在下）---');
        for (final e in recent) {
          sb.writeln(e.summary);
        }
      }
    } catch (e) {
      sb.writeln('读取系统日志失败: $e');
    }

    // 电脑清单概况：这是「手机记录 vs 电脑实际文件」最直接的证据。
    // 不做逐文件校验（那是接收端 /verify 的事，App 侧复算一遍代价太高），
    // 只报条数与构成，够判断「清单是不是空的」「有没有退化成推断数据」。
    try {
      if (_config.isConfigured) {
        final raw = await ServerClient(_config).downloadManifest();
        sb.writeln('--- 电脑清单概况 ---');
        if (raw == null || raw.isEmpty) {
          sb.writeln('拉取失败或清单为空（接收端可能没启动）');
        } else {
          final byPath = <String, Map<String, dynamic>>{};
          for (final e in raw) {
            final p = e['serverPath'];
            if (p is String) byPath[p] = e;
          }
          var inferred = 0, live = 0;
          for (final e in byPath.values) {
            if (e['inferred'] == true) inferred++;
            if (e['mediaType'] == 'live_photo') live++;
          }
          sb.writeln('清单总行数: ${raw.length}（去重后 ${byPath.length} 个文件）');
          sb.writeln('实况照片: $live 个');
          sb.writeln('推断数据(inferred=true): $inferred 个'
              '${inferred > 0 ? '  ← 这些是按文件名反推的，重装 App 后会被权威数据覆盖' : ''}');
          sb.writeln('本机记录: $localRecordCount 条'
              '${localRecordCount == 0 && byPath.isNotEmpty ? '  ← 本机记录为空（沙盒丢过），但电脑清单有数据' : ''}');
        }
      }
    } catch (e) {
      sb.writeln('电脑清单概况读取失败: $e');
    }

    return sb.toString();
  }

  /// 把诊断日志复制到剪贴板
  Future<void> _copyDiagnostics() async {
    final text = await _buildDiagnostics();
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('诊断日志已复制，可直接粘贴发送')),
        );
      }
    } catch (e) {
      _addLog('复制失败: $e');
    }
  }

  /// 把诊断日志上传到电脑，保存为 app_diagnostics.log
  Future<void> _uploadDiagnostics() async {
    if (_isOperating) return;
    if (!_config.isConfigured) {
      _addLog('❌ 未配置服务器地址，无法上传日志');
      return;
    }
    final text = await _buildDiagnostics();
    setState(() => _testing = true);
    _addLog('正在上传诊断日志到电脑...');
    final client = ServerClient(_config);
    final error = await client.uploadDiagnostics(text);
    if (!mounted) return;
    setState(() => _testing = false);
    if (error == null) {
      _addLog('✅ 诊断日志已上传到电脑：iPhoneBackup\\app_diagnostics.log');
    } else {
      _addLog('❌ 上传诊断日志失败：$error');
    }
  }

  /// 扫码配置：扫电脑屏幕上的配对二维码，自动填地址与访问密钥
  ///
  /// 只负责「填输入框」，不跳过「保存并测试连接」—— 让连接结果摆在前台，
  /// 扫完就知道通不通，避免把不通的配置存下去后面全批失败。
  Future<void> _scanQrCode() async {
    if (_scanning || _isOperating) return;
    setState(() => _scanning = true);
    try {
      final info = await QrScanner.scan();
      if (!mounted) return;
      if (info == null) {
        _addLog('已取消扫码');
        return;
      }
      _addressController.text = info.address;
      _tokenController.text = info.token;
      setState(() {
        _connectionOk = false;
        _connectionHint = '已填入 ${info.address}，点「保存并测试连接」验证';
      });
      _addLog('扫码成功：${info.address}'
          '${info.token.isEmpty ? '（无访问密钥）' : '（密钥 ${info.token.length} 位）'}');
      // 二维码里带了调试桥信息（pb2）就一并存下来，「实时调试」页打开即用
      if (info.hasDebug) {
        await DebugBridgeConfig(
          address: info.debugAddress!.trim(),
          token: info.debugToken!.trim(),
        ).save();
        _addLog('调试桥信息已保存：${info.debugAddress}'
            '（打开「实时调试」直接可连，无需再填）');
      }
      // 扫完立刻验一次：二维码格式是公开的，别的实现（别的分支 / 别的 AI 版本）
      // 也能生成一张长得一样的码。只有真正请求一次 /ping 并核对 impl，
      // 才能确定「这台到底是不是本项目的那一套接收端」。
      if (mounted) await _saveAndTest();
    } on QrScanException catch (e) {
      if (!mounted) return;
      _addLog('扫码失败：${e.message}');
      _showSnack(e.message);
    } on PlatformException catch (e) {
      // 旧版 App 没有扫码通道时会走到这里（MissingPluginException），
      // 这时候说「更新 App」比说「扫码失败」有用得多
      if (!mounted) return;
      _addLog('扫码失败：${e.message}');
      _showSnack('当前版本不支持扫码，请更新 App');
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  void _showSnack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// 解析输入框里的地址与数量上限，非法时返回 null
  ServerConfig? _parseInput() {
    return ServerConfig.parseAddress(
      _addressController.text,
      token: _tokenController.text,
      backupLimit: _parseLimit(),
    );
  }

  Future<void> _saveAndTest() async {
    final parsed = _parseInput();
    if (parsed == null) {
      setState(() {
        _connectionOk = false;
        _connectionHint = '地址格式不正确，示例：192.168.1.10:8080 或 nas.local:8080';
      });
      return;
    }

    await parsed.save();
    if (!mounted) return;
    setState(() {
      _config = parsed;
      _connectionOk = false;
      _connectionHint = '正在请求本地网络权限，若弹出「允许访问本地网络」请点允许...';
      _testing = true;
    });

    // iOS 14+ 首次访问局域网必须授权，单播连接不足以触发系统询问，
    // 这里主动做一次 Bonjour 探测把授权窗逼出来
    await PhotoLibraryHelper.requestLocalNetworkPermission();
    if (!mounted) return;
    setState(() {
      _connectionHint = '正在测试连接...';
    });

    final error = await ServerClient(parsed).testConnection();
    if (!mounted) return;
    setState(() {
      _testing = false;
      _connectionOk = error == null;
      _connectionHint = error ?? '连接正常，可以开始备份';
    });
    _addLog(error == null
        ? '服务器连接正常：${parsed.baseUrl}'
        : '服务器连接异常：$error');
  }

  /// 打开相册勾选页，只备份选中的那几张
  Future<void> _pickAndBackup() async {
    if (_isOperating) return;
    final picked = await Navigator.push<List<String>>(
      context,
      MaterialPageRoute(builder: (_) => const PickAssetsPage()),
    );
    if (picked == null || picked.isEmpty) return;
    if (!mounted) return;
    await _startBackup(onlyIds: picked);
  }

  Future<void> _startBackup({List<String>? onlyIds}) async {
    if (_isOperating) return;

    // 传输期间保持屏幕常亮，防止息屏导致中断
    await WakelockPlus.enable();

    setState(() {
      _isOperating = true;
      _progress = 0;
      _completed = 0;
      _total = 0;
      _uploadedBytes = 0;
      _statusText = onlyIds == null ? '正在备份...' : '正在备份所选照片...';
    });

    // 勾选模式下范围完全由勾选决定，与「数量上限」不叠加
    final limit = onlyIds == null ? _parseLimit() : 0;
    _addLog('${onlyIds == null ? '开始增量备份' : '开始备份所选 ${onlyIds.length} 张'}'
        ' → ${_config.isConfigured ? _config.baseUrl : '未配置服务器'}'
        '${onlyIds != null ? '（不跳过已备份，内容一致时由接收端判定）' : limit > 0 ? '（只备份最新 $limit 个）' : '（不限制数量）'}');

    _backupSubscription =
        _backupManager.startBackup(limit: limit, onlyIds: onlyIds).listen(
      (progress) {
        if (!mounted) return;
        setState(() {
          _completed = progress.completed;
          _total = progress.total;
          _progress = progress.percentage;
          _uploadedBytes = progress.uploadedBytes;
          if (progress.currentFile != null) {
            _statusText = progress.currentFile!;
          }
        });

        // 单文件失败只记日志，不中断整批（fatal 才是终止信号）
        if (progress.logMessage != null) {
          _addLog(progress.logMessage!);
        } else if (progress.error != null) {
          _addLog(progress.fatal ? '❌ ${progress.error}' : '⚠️ ${progress.error}');
        }

        if (progress.fatal) {
          _finishOperation();
          _loadStats();
        }
      },
      onError: (error) {
        _addLog('❌ 备份失败: $error');
        _finishOperation();
      },
      onDone: () {
        _finishOperation();
        _loadStats();
      },
    );
  }

  Future<void> _startRestore() async {
    if (_isOperating) return;

    // 下载期间保持屏幕常亮
    await WakelockPlus.enable();

    setState(() {
      _isOperating = true;
      _progress = 0;
      _completed = 0;
      _total = 0;
      _uploadedBytes = 0;
      _statusText = '正在从电脑恢复...';
    });

    _addLog('开始恢复：从 ${_config.isConfigured ? _config.baseUrl : '未配置服务器'} 拉回相册');

    _restoreSubscription = _restoreManager.startRestore().listen(
      (progress) {
        if (!mounted) return;
        setState(() {
          _completed = progress.completed;
          _total = progress.total;
          _progress = progress.percentage;
          _uploadedBytes = progress.downloadedBytes;
          if (progress.currentFile != null) {
            _statusText = progress.currentFile!;
          }
        });

        if (progress.logMessage != null) {
          _addLog(progress.logMessage!);
        } else if (progress.error != null) {
          _addLog(progress.fatal ? '❌ ${progress.error}' : '⚠️ ${progress.error}');
        }

        if (progress.fatal) {
          _finishOperation();
        }
      },
      onError: (error) {
        _addLog('❌ 恢复失败: $error');
        _finishOperation();
      },
      onDone: () {
        _finishOperation();
      },
    );
  }

  void _finishOperation() {
    if (!mounted) return;
    WakelockPlus.disable();
    setState(() {
      _isOperating = false;
      if (!_statusText.contains('完成') &&
          !_statusText.contains('取消') &&
          !_statusText.contains('结束')) {
        _statusText = '操作结束';
      }
    });
  }

  void _cancelOperation() {
    _backupManager.cancel();
    _restoreManager.cancel();
    _backupSubscription?.cancel();
    _restoreSubscription?.cancel();
    WakelockPlus.disable();
    setState(() {
      _isOperating = false;
      _statusText = '操作已取消';
    });
    _addLog('操作已取消');
  }

  /// 重置本机记录：清空「已备份 / 已恢复」状态，服务器设置保持不变
  Future<void> _confirmResetRecords() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重置备份记录？'),
        content: const Text(
          '将清除本机记录：哪些照片已备份、哪些已恢复到相册。\n\n'
          '不会影响：\n'
          '· 服务器设置（地址 / 密钥 / 数量上限）\n'
          '· 电脑上已经收到的文件\n\n'
          '重置后下次备份会重新核对全部照片；电脑上已存在的文件会被接收端'
          '识别为「同名同大小」而跳过，不会重复占用空间。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('确认重置'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      await _backupManager.resetRecords();
      await _restoreManager.clearRestoreState();
      if (!mounted) return;
      setState(() {
        _backedCount = 0;
      });
      _addLog('✅ 已重置本机记录（服务器设置保留），下次备份会重新核对全部照片');
    } catch (e) {
      _addLog('❌ 重置失败: $e');
    }
  }

  String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F5F7),
      appBar: AppBar(
        title: const Text('相册备份'),
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF1D1D1F),
      ),
      body: SafeArea(
        // 数字键盘没有「收起」键，点页面空白处主动收起
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildStatusCard(),
                const SizedBox(height: 16),
                _buildServerCard(),
                const SizedBox(height: 16),
                _buildProgressCard(),
                const SizedBox(height: 16),
                _buildActionCard(),
                const SizedBox(height: 16),
                _buildLogCard(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStatusCard() {
    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _buildStatItem('已备份', '$_backedCount', Icons.cloud_done_outlined),
            _buildStatItem('状态', _isOperating ? '运行中' : '就绪', Icons.info_outline),
            _buildStatItem(
              '服务器',
              _config.isConfigured ? '已配置' : '未配置',
              Icons.dns_outlined,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatItem(String label, String value, IconData icon) {
    return Column(
      children: [
        Icon(icon, color: Colors.blue, size: 24),
        const SizedBox(height: 8),
        Text(
          value,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        Text(label, style: TextStyle(fontSize: 12, color: Colors.grey.shade600)),
      ],
    );
  }

  Widget _buildServerCard() {
    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '服务器设置',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
            ),
            const SizedBox(height: 4),
            Text(
              '在电脑上运行接收端脚本后，把下面地址填成电脑的 IP 或域名；'
              '也可以点「扫码配置」扫电脑屏幕上的配对二维码',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: (_isOperating || _scanning) ? null : _scanQrCode,
                icon: _scanning
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.qr_code_scanner, size: 20),
                label: Text(_scanning ? '等待扫码...' : '扫码配置'),
              ),
            ),
            const SizedBox(height: 4),
            TextField(
              controller: _addressController,
              enabled: !_isOperating,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '电脑地址（可带端口）',
                hintText: '例如 192.168.1.10:8080',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _tokenController,
              enabled: !_isOperating,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '访问密钥（接收端未启用可留空）',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _limitController,
              enabled: !_isOperating,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '只备份最新 N 个（留空 = 全部）',
                              hintText: '例如填 10：只传最新 10 张，已传过不再传；想备份更老的就调大数字',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            _buildButton(
              label: _testing ? '测试中...' : '保存并测试连接',
              icon: Icons.wifi_tethering,
              color: Colors.teal,
              onPressed: (_isOperating || _testing) ? null : _saveAndTest,
            ),
            if (_connectionHint != null) ...[
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    _connectionOk ? Icons.check_circle : Icons.error_outline,
                    size: 16,
                    color: _connectionOk ? Colors.green : Colors.orange,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _connectionHint!,
                      style: TextStyle(
                        fontSize: 12,
                        color: _connectionOk
                            ? Colors.green.shade700
                            : Colors.orange.shade800,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProgressCard() {
    if (_total == 0 && !_isOperating) {
      return const SizedBox.shrink();
    }

    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  '进度',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                ),
                Text(
                  _total > 0 ? '$_completed / $_total' : '',
                  style: TextStyle(color: Colors.grey.shade600, fontSize: 14),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: _total > 0 ? _progress / 100 : 0,
                minHeight: 8,
                backgroundColor: Colors.grey.shade200,
                valueColor: const AlwaysStoppedAnimation<Color>(Colors.blue),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '${_progress.toStringAsFixed(1)}%',
                  style: TextStyle(fontSize: 14, color: Colors.grey.shade600),
                ),
                if (_uploadedBytes > 0)
                  Text(
                    '已传输 ${_formatBytes(_uploadedBytes)}',
                    style: TextStyle(fontSize: 14, color: Colors.grey.shade600),
                  ),
              ],
            ),
            if (_statusText.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                _statusText,
                style: const TextStyle(fontSize: 13),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildActionCard() {
    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '操作',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: _buildButton(
                    label: '备份到电脑',
                    icon: Icons.cloud_upload_outlined,
                    color: Colors.blue,
                    onPressed: _isOperating ? null : _startBackup,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildButton(
                    label: '从电脑恢复',
                    icon: Icons.cloud_download_outlined,
                    color: Colors.green,
                    onPressed: _isOperating ? null : _startRestore,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _isOperating ? null : _pickAndBackup,
                icon: const Icon(Icons.checklist_rounded, size: 18),
                label: const Text('选择照片备份（只传勾选的）'),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ),
            if (_isOperating) ...[
              const SizedBox(height: 12),
              _buildButton(
                label: '取消操作',
                icon: Icons.cancel_outlined,
                color: Colors.red,
                onPressed: _cancelOperation,
              ),
            ],
            const SizedBox(height: 8),
            Text(
              '备份会跳过已传过的（「选择照片备份」除外：勾了就传一遍，'
              '内容没变时电脑端会判为跳过）；'
              '恢复只把「相册里已经没有了」的照片导回来，照片还在手机上的不会重复导入。',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
            const Divider(height: 24),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _isOperating ? null : _confirmResetRecords,
                icon: const Icon(Icons.restart_alt, size: 18),
                label: const Text('重置备份记录'),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.orange.shade800,
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
            Text(
              '清空本机记录，让下次备份重新核对全部照片（服务器设置保留）',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
            ),
            const Divider(height: 24),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _isOperating
                    ? null
                    : () => Navigator.of(context).push(
                          MaterialPageRoute(
                              builder: (_) => const ComparePage()),
                        ),
                icon: const Icon(Icons.compare_arrows, size: 18),
                label: const Text('备份信息对比'),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
            Text(
              '逐项对比「电脑上的备份记录」与「手机里的原图」，'
              '看清备份到底存了什么、丢了什么',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
            ),
            const Divider(height: 24),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _isOperating
                    ? null
                    : () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const VerifyPage(),
                          ),
                        ),
                icon: const Icon(Icons.fact_check_outlined, size: 18),
                label: const Text('往返验证'),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
            Text(
              '自己选一张，把备份恢复到相册里，再和原图逐项比对'
              '（会在相册留下副本，验完可清理）',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
            ),
            const Divider(height: 24),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _isOperating ? null : () => _openLogsPage(context),
                icon: const Icon(Icons.bug_report, size: 18),
                label: const Text('日志与崩溃分析'),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
            Text(
              '查看本机日志与崩溃记录，一键上报到电脑 iPhoneBackup\\logs\\',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade500),
            ),
          ],
        ),
      ),
    );
  }

  /// 打开日志页；进入前先自动上报一次
  ///
  /// 用户闪退后重新打开 App，意图通常就是「把日志发过去」，
  /// 不该还要他再点一次按钮。失败静默（接收端可能没启动），
  /// 页面上仍可手动重试。
  Future<void> _openLogsPage(BuildContext context) async {
    final config = _config;
    if (config.isConfigured) {
      final logs = LogService.instance;
      logs.attachClient(ServerClient(config));
      try {
        final n = await logs.upload();
        if (mounted && n > 0) {
          _addLog('✅ 已自动上报 $n 个日志文件（含可能的崩溃日志）');
        }
      } catch (_) {
        // 接收端没启动时静默失败，页面上可以手动重试
      }
    }
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => const LogsPage(),
      ),
    );
  }

  Widget _buildButton({
    required String label,
    required IconData icon,
    required Color color,
    VoidCallback? onPressed,
  }) {
    return SizedBox(
      height: 48,
      child: ElevatedButton.icon(
        onPressed: onPressed,
        icon: Icon(icon, size: 20),
        label: Text(label, style: const TextStyle(fontSize: 14)),
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          disabledBackgroundColor: Colors.grey.shade300,
          disabledForegroundColor: Colors.grey.shade500,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          elevation: 0,
        ),
      ),
    );
  }

  Widget _buildLogCard() {
    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  '操作日志',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 实时调试：让电脑端在**不改包**的前提下回读这台手机的
                    // 资源与编辑附件、并跑一次受控往返。只在空闲时开放，
                    // 避免与备份/恢复抢相册。
                    TextButton.icon(
                      onPressed: _isOperating
                          ? null
                          : () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                    builder: (_) => const LiveDebugPage()),
                              ),
                      icon: const Icon(Icons.bug_report_outlined, size: 15),
                      label: const Text('实时调试',
                          style: TextStyle(fontSize: 12)),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    // 滤镜扫描：只读相册里已有的配方，不写任何数据。
                    // 用途是把「effectName → 中文名」这张实测表补齐 ——
                    // 没挂过的滤镜系统里没有痕迹，只能靠扫已用。
                    TextButton.icon(
                      onPressed: _isOperating
                          ? null
                          : () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                    builder: (_) => const EffectScanPage()),
                              ),
                      icon: const Icon(Icons.filter_vintage, size: 15),
                      label: const Text('滤镜扫描',
                          style: TextStyle(fontSize: 12)),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    if (_logs.isNotEmpty)
                      TextButton(
                        onPressed: () {
                          setState(() {
                            _logs.clear();
                          });
                        },
                        child:
                            const Text('清空', style: TextStyle(fontSize: 13)),
                      ),
                  ],
                ),
              ],
            ),
            // ---- 版本标识 + 诊断日志导出 ----
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(
                  child: Text(
                    AppInfo.display,
                    style: const TextStyle(
                      fontSize: 11,
                      color: Colors.grey,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton.icon(
                      onPressed: _isOperating ? null : _copyDiagnostics,
                      icon: const Icon(Icons.copy, size: 15),
                      label: const Text('复制日志',
                          style: TextStyle(fontSize: 12)),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: (_isOperating || _testing)
                          ? null
                          : _uploadDiagnostics,
                      icon: const Icon(Icons.cloud_upload_outlined, size: 15),
                      label: Text(_testing ? '上传中...' : '上传到电脑',
                          style: const TextStyle(fontSize: 12)),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              height: 260,
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E1E),
                borderRadius: BorderRadius.circular(8),
              ),
              child: _logs.isEmpty
                  ? const Center(
                      child: Text(
                        '暂无日志',
                        style: TextStyle(color: Color(0xFF86868B)),
                      ),
                    )
                  : ListView.builder(
                      controller: _logScrollController,
                      padding: const EdgeInsets.all(12),
                      itemCount: _logs.length,
                      itemBuilder: (context, index) {
                        return Text(
                          _logs[index],
                          style: const TextStyle(
                            color: Color(0xFF98C379),
                            fontSize: 12,
                            fontFamily: 'monospace',
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
