import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';


const githubRepo = 'kwanene08-ux/gps-net-monitor';
const MethodChannel _nativeGps = MethodChannel('gps_net_monitor/native_gps');
const EventChannel _nativeGpsEvents =
    EventChannel('gps_net_monitor/native_gps_events');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const GPSNetMonitorApp());
}

class GPSNetMonitorApp extends StatelessWidget {
  const GPSNetMonitorApp({super.key});
  @override Widget build(BuildContext context) => MaterialApp(
    title: 'GPS Net Monitor', debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
    home: const Dashboard(),
  );
}

class Dashboard extends StatefulWidget { const Dashboard({super.key}); @override State<Dashboard> createState() => _DashboardState(); }
class _DashboardState extends State<Dashboard> {
  Map<String, dynamic> _data = {};
  bool _running = false, _checking = false;
  String _updateText = 'กดเพื่อเช็คเวอร์ชัน';
  final List<String> _logs = [];
  DateTime? _started;
  Timer? _refreshTimer;
  DateTime? _lastNativePoll;
  bool _nativeBusy = false;
  bool _agpsBusy = false;
  String _agpsStatus = 'ยังไม่ได้สั่งอัปเดต A-GPS';
  bool _serviceBusy = false;
  StreamSubscription<dynamic>? _gpsSubscription;
int _gpsEventVersion = 0;

  @override
  void initState() {
    super.initState();
    _gpsSubscription = _nativeGpsEvents.receiveBroadcastStream().listen(
      _onNativeGpsEvent,
      onError: (Object error) {
        debugPrint('Native GPS event error: $error');
      },
    );
    _restore();
    unawaited(_refreshNativeStatus());

    _refreshTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;

      double? ageFromTimestamp(dynamic value) {
        DateTime? timestamp;
        if (value is num) {
          timestamp = DateTime.fromMillisecondsSinceEpoch(value.toInt());
        } else if (value is String) {
          timestamp = DateTime.tryParse(value);
        }
        if (timestamp == null) return null;
        return DateTime.now().difference(timestamp).inMilliseconds
                .clamp(0, 86400000) /
            1000.0;
      }

      final rawAge = ageFromTimestamp(_data['gpsRawFixTimestamp']);
      final positionAge = ageFromTimestamp(_data['fixTimestamp']);
      final rawFresh = _running && rawAge != null && rawAge <= 3.0;
      final positionFresh =
          _running && positionAge != null && positionAge <= 3.0;
      if (_data['gpsRawAgeSeconds'] != rawAge ||
          _data['gpsPositionAgeSeconds'] != positionAge ||
          _data['gpsRawFresh'] != rawFresh ||
          _data['gpsPositionFresh'] != positionFresh ||
          _data['gpsFresh'] != rawFresh) {
        setState(() {
          _data = {
            ..._data,
            'gpsRawAgeSeconds': rawAge,
            'gpsPositionAgeSeconds': positionAge,
            'gpsRawFresh': rawFresh,
            'gpsPositionFresh': positionFresh,
            'ageSeconds': rawAge,
            'gpsFresh': rawFresh,
          };
        });
      }

      final lastPoll = _lastNativePoll;
      if (lastPoll == null ||
          DateTime.now().difference(lastPoll) >= const Duration(seconds: 10)) {
        unawaited(_refreshNativeStatus());
      }
    });
  }

  void _onNativeGpsEvent(dynamic event) {
    if (event is! Map || !mounted) return;
    _gpsEventVersion++;

    final data = Map<String, dynamic>.from(event);
    setState(() {
      _data = {..._data, ...data};
      if (data['gpsServiceRunning'] is bool) {
        _running = data['gpsServiceRunning'] as bool;
      }
    });
  }

  Future<void> _refreshNativeStatus() async {
    if (_nativeBusy) return;
    _nativeBusy = true;
    _lastNativePoll = DateTime.now();
    final eventVersion = _gpsEventVersion;

    const gpsKeys = <String>{
      'gpsStatus',
      'gpsSourceStatus',
      'gpsAcceptedStatus',
      'provider',
      'gpsRawFixCount',
      'gpsAcceptedFixCount',
      'gpsRejectedFixCount',
      'gpsAcquisitionSeconds',
      'gpsRawAccuracy',
      'gpsLastRejectReason',
      'gpsTimeToFirstFixSeconds',
      'satellites',
      'satellitesUsed',
      'satelliteStatus',
      'cn0MeanDbHz',
      'cn0MaxDbHz',
      'satellitesStrong',
      'latitude',
      'longitude',
      'accuracy',
      'speedKmh',
      'fixTimestamp',
      'gpsFresh',
      'gpsRawFixTimestamp',
      'gpsRawAgeSeconds',
      'gpsRawFresh',
      'gpsPositionAgeSeconds',
      'gpsPositionFresh',
      'ageSeconds',
      'gpsServiceRunning',
    };

    try {
      final status = await const MethodChannel(
        'gps_net_monitor/native_status',
      ).invokeMapMethod<String, dynamic>('getNativeStatus');

      if (!mounted || status == null) return;

      final nonGpsStatus = Map<String, dynamic>.fromEntries(
        status.entries.where((entry) => !gpsKeys.contains(entry.key)),
      );

      setState(() {
        _data = {..._data, ...nonGpsStatus};

        // Do not let an older poll override a newer GPS event.
        if (eventVersion == _gpsEventVersion &&
            status['gpsServiceRunning'] is bool) {
          _running = status['gpsServiceRunning'] as bool;
        }
      });
    } catch (e) {
      debugPrint('อ่านสถานะ Android ไม่สำเร็จ: $e');
    } finally {
      _nativeBusy = false;
    }
  }

  Future<void> _restore() async {
    final eventVersion = _gpsEventVersion;
    try {
      final status = await _nativeGps.invokeMapMethod<String, dynamic>(
        'getGpsStatus',
      );
      if (!mounted || status == null) return;

      final data = status['data'];
      setState(() {
        // Keep a newer EventChannel snapshot if one arrived during restore.
        if (eventVersion != _gpsEventVersion) return;

        _running = status['running'] == true;
        if (data is Map) {
          _data = {..._data, ...Map<String, dynamic>.from(data)};
        }
      });
    } catch (e) {
      debugPrint('กู้คืนสถานะ Native GPS ไม่สำเร็จ: $e');
      _snack('อ่านสถานะ GPS ไม่สำเร็จ กรุณาลองเปิดแอปใหม่');
    }
  }

  void _log(String s) { final now = DateTime.now(); _logs.insert(0, '${now.hour.toString().padLeft(2,'0')}:${now.minute.toString().padLeft(2,'0')} $s'); if (_logs.length > 30) _logs.removeLast(); }
  Future<void> _startStop() async {
    if (_serviceBusy) return;
    setState(() => _serviceBusy = true);
    try {
      if (_running) {
        await _nativeGps.invokeMethod<bool>('stopGps');
        if (!mounted) return;
        setState(() => _running = false);
        _log('หยุด Native GPS');
        _snack('หยุดบริการ GPS แล้ว');
        return;
      }

      final loc = await Permission.locationWhenInUse.request();
      if (!loc.isGranted) {
        _snack('ต้องอนุญาตตำแหน่งแบบแม่นยำก่อน');
        return;
      }

      if (Platform.isAndroid) {
        await Permission.notification.request();
        if (!(await Permission.phone.status).isGranted) {
          await Permission.phone.request();
        }
      }

      await _nativeGps.invokeMethod<bool>('startGps');
      if (!mounted) return;
      setState(() {
        _running = true;
        _started = DateTime.now();
      });
      _log('เริ่ม Native GPS');
      _snack('เริ่มบริการ Native GPS แล้ว');
      unawaited(_restore());
    } catch (e) {
      debugPrint('Native GPS start/stop failed: $e');
      _snack('สั่ง Native GPS ไม่สำเร็จ: $e');
      unawaited(_restore());
    } finally {
      if (mounted) setState(() => _serviceBusy = false);
    }
  }
  void _snack(String s) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s))); }
  Future<void> _settings(String type) async {
    try {
      if (type == 'location') {
        await Geolocator.openLocationSettings();
      } else {
        await openAppSettings();
      }
    } catch (e) {
      debugPrint('เปิดการตั้งค่าไม่สำเร็จ: $e');
      _snack('เปิดการตั้งค่าไม่สำเร็จ กรุณาเปิดจากการตั้งค่าโทรศัพท์');
    }
  }
Future<void> _runAgpsAction({required bool reset}) async {
    if (_agpsBusy) return;
    if (reset) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('ยืนยัน Reset A-GPS?'),
          content: const Text(
            'คำสั่งนี้จะขอให้ระบบล้างข้อมูลช่วย GPS ทั้งหมดที่ผู้ให้บริการเปิดให้ล้างได้ '
            'อาจทำให้การหาตำแหน่งครั้งถัดไปช้าลง และไม่ใช่วิธีแก้ GPS กระโดดที่ควรกดเป็นประจำ',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('ยกเลิก'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('ยืนยันล้างข้อมูล'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    setState(() {
      _agpsBusy = true;
      _agpsStatus = reset ? 'กำลังส่งคำสั่ง Reset…' : 'กำลังส่งคำขออัปเดต A-GPS…';
    });
    try {
      final loc = await Permission.locationWhenInUse.request();
      if (!loc.isGranted) {
        throw PlatformException(code: 'location_permission', message: 'ต้องอนุญาตตำแหน่งแบบแม่นยำก่อน');
      }
      final result = await const MethodChannel('gps_net_monitor/native_status')
          .invokeMapMethod<String, dynamic>(reset ? 'resetAgps' : 'refreshAgps');
      final message = (result?['message'] ?? 'Android ไม่ส่งรายละเอียดผลลัพธ์กลับมา').toString();
      final displayMessage = result?['ok'] == true ? message : '⚠️ $message';
      if (mounted) {
        setState(() => _agpsStatus = displayMessage);
        _snack(displayMessage);
      }
    } on PlatformException catch (e) {
      final message = e.message ?? 'ไม่สามารถสั่งงาน A-GPS ได้';
      if (mounted) {
        setState(() => _agpsStatus = message);
        _snack(message);
      }
    } catch (e) {
      final message = 'สั่งงาน A-GPS ไม่สำเร็จ: $e';
      if (mounted) {
        setState(() => _agpsStatus = message);
        _snack(message);
      }
    } finally {
      if (mounted) setState(() => _agpsBusy = false);
    }
  }

  Future<void> _checkUpdate() async {
    if (_checking) return;
    if (mounted) {
      setState(() {
        _checking = true;
        _updateText = 'กำลังตรวจสอบ…';
      });
    }

    try {
      final releaseUri = Uri.https(
        'api.github.com',
        '/repos/$githubRepo/releases/latest',
      );
      final releaseResponse = await http.get(
        releaseUri,
        headers: const {
          'Accept': 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
        },
      ).timeout(const Duration(seconds: 20));

      if (releaseResponse.statusCode != 200) {
        throw Exception('GitHub ตอบกลับ HTTP ${releaseResponse.statusCode}');
      }

      final decoded = jsonDecode(releaseResponse.body);
      if (decoded is! Map<String, dynamic>) {
        throw Exception('ข้อมูล Release ไม่ถูกต้อง');
      }

      final latest = (decoded['tag_name'] ?? '')
          .toString()
          .replaceFirst(RegExp(r'^v'), '')
          .trim();
      if (latest.isEmpty) throw Exception('Release ไม่มีหมายเลขเวอร์ชัน');

      final current = (await PackageInfo.fromPlatform()).version;
      if (_compare(latest, current) <= 0) {
        if (mounted) setState(() => _updateText = '✅ ใช้เวอร์ชันล่าสุดแล้ว (v$current)');
        return;
      }

      final rawAssets = decoded['assets'];
      final assets = rawAssets is List ? rawAssets.whereType<Map>().toList() : <Map>[];
      Map? apk;
      for (final asset in assets) {
        if ((asset['name'] ?? '').toString() == 'app-release.apk') {
          apk = asset;
          break;
        }
      }
      if (apk == null) {
        for (final asset in assets) {
          if ((asset['name'] ?? '').toString().toLowerCase().endsWith('.apk')) {
            apk = asset;
            break;
          }
        }
      }
      if (apk == null) throw Exception('Release ไม่มีไฟล์ APK');

      final downloadUrl = Uri.tryParse((apk['browser_download_url'] ?? '').toString());
      if (downloadUrl == null ||
          downloadUrl.scheme != 'https' ||
          downloadUrl.host != 'github.com') {
        throw Exception('ลิงก์ดาวน์โหลด APK ไม่ถูกต้อง');
      }

      if (mounted) setState(() => _updateText = '🔄 พบ v$latest — กำลังดาวน์โหลด APK');
      final downloadResponse = await http.get(downloadUrl)
          .timeout(const Duration(minutes: 3));
      if (downloadResponse.statusCode != 200 || downloadResponse.bodyBytes.isEmpty) {
        throw Exception('ดาวน์โหลด APK ไม่สำเร็จ (HTTP ${downloadResponse.statusCode})');
      }

      final directory = await getExternalStorageDirectory() ??
          await getApplicationSupportDirectory();
      final file = File('${directory.path}/gps-net-monitor-update.apk');
      await file.writeAsBytes(downloadResponse.bodyBytes, flush: true);
      final size = await file.length();
      if (size < 1000000) {
        await file.delete();
        throw Exception('ไฟล์ APK ที่ดาวน์โหลดมีขนาดผิดปกติ');
      }

      if (mounted) setState(() => _updateText = 'ดาวน์โหลด v$latest แล้ว — กำลังเปิดตัวติดตั้ง');
      final openResult = await OpenFilex.open(file.path);
      if (mounted) {
        final opened = openResult.type.toString().toLowerCase().contains('done');
        final message = opened
            ? 'เปิดตัวติดตั้งสำหรับ v$latest แล้ว กรุณายืนยันติดตั้ง'
            : 'ดาวน์โหลด v$latest แล้ว แต่เปิดตัวติดตั้งไม่สำเร็จ: ${openResult.message}';
        setState(() => _updateText = message);
      }
    } catch (e) {
      debugPrint('ตรวจอัปเดตไม่สำเร็จ: $e');
      if (mounted) setState(() => _updateText = 'ตรวจอัปเดตไม่ได้: $e');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }
  int _compare(String a, String b) {
    List<int> parts(String value) => value
        .split('.')
        .map((part) => int.tryParse(part.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final left = parts(a);
    final right = parts(b);
    final length = left.length > right.length ? left.length : right.length;
    for (var i = 0; i < length; i++) {
      final x = i < left.length ? left[i] : 0;
      final y = i < right.length ? right[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    return 0;
  }
  @override
  void dispose() {
    _refreshTimer?.cancel();
    _gpsSubscription?.cancel();
    super.dispose();
  }
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final rawAccuracy = _data['accuracy'];
    final accuracy = rawAccuracy is num ? rawAccuracy.toDouble() : null;
    final dbm = _data['dbm'] is num ? (_data['dbm'] as num).toInt() : null;
    final gpsFresh = (_data['gpsRawFresh'] as bool?) ?? (_data['gpsFresh'] == true);
    final gpsPositionFresh = (_data['gpsPositionFresh'] as bool?) ?? gpsFresh;

    final accuracyValue = accuracy == null || !accuracy.isFinite || accuracy < 0
        ? 'N/A'
        : '±${accuracy.toStringAsFixed(1)} ม.';
    final speedValue = _data['speedKmh'] is num
        ? '${(_data['speedKmh'] as num).toStringAsFixed(1)} กม./ชม.'
        : 'N/A';
    final statusTitle = !_running
        ? 'ยังไม่เริ่มติดตาม'
        : !gpsFresh
            ? 'กำลังค้นหาสัญญาณ GNSS'
            : !gpsPositionFresh
                ? 'รับสัญญาณแล้ว · คงพิกัดล่าสุด'
                : accuracy != null && accuracy <= 10
                    ? 'GPS อยู่ในเกณฑ์ดี'
                    : 'กำลังติดตาม GPS';
    final statusColor = !_running
        ? scheme.outline
        : !gpsFresh
            ? Colors.orange.shade700
            : !gpsPositionFresh
                ? Colors.orange.shade700
                : accuracy != null && accuracy <= 10
                    ? Colors.green.shade700
                    : scheme.primary;

    final satelliteValue = _satelliteText();
    final gpsStatusValue = (_data['gpsStatus'] ?? 'รอข้อมูล GPS').toString();
    final rawFixCount = (_data['gpsRawFixCount'] ?? 0).toString();
    final acceptedFixCount = (_data['gpsAcceptedFixCount'] ?? 0).toString();
    final rejectedFixCount = (_data['gpsRejectedFixCount'] ?? 0).toString();

    return Scaffold(
      backgroundColor: const Color(0xFFF4F7F7),
      appBar: AppBar(
        titleSpacing: 18,
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('GPS Net Monitor', style: TextStyle(fontWeight: FontWeight.w700)),
            Text('GNSS และเครือข่ายมือถือ', style: TextStyle(fontSize: 11, fontWeight: FontWeight.normal)),
          ],
        ),
        backgroundColor: const Color(0xFFF4F7F7),
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        actions: [
          IconButton(
            tooltip: 'ตั้งค่าแอป',
            onPressed: () => _settings('app'),
            icon: const Icon(Icons.settings_outlined),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          children: [
            Card(
              elevation: 0,
              color: statusColor.withOpacity(0.09),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(color: statusColor.withOpacity(0.18)),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        color: statusColor.withOpacity(0.13),
                        borderRadius: BorderRadius.circular(15),
                      ),
                      child: Icon(Icons.satellite_alt_rounded, color: statusColor, size: 26),
                    ),
                    const SizedBox(width: 13),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('สถานะ GNSS', style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
                          const SizedBox(height: 3),
                          Text(statusTitle, style: TextStyle(color: statusColor, fontSize: 16, fontWeight: FontWeight.w700)),
                          const SizedBox(height: 3),
                          Text(gpsStatusValue, maxLines: 2, overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 11)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(_running ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                      color: statusColor, size: 19),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              elevation: 0,
              color: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.my_location_rounded, color: scheme.primary, size: 20),
                        const SizedBox(width: 8),
                        const Text('ภาพรวมตำแหน่ง', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                        const Spacer(),
                        Text('GPS_PROVIDER', style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 10)),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(child: _metricTile('ความแม่นยำ', accuracyValue, Icons.gps_fixed_rounded)),
                        const SizedBox(width: 10),
                        Expanded(child: _metricTile('ดาวเทียม', satelliteValue, Icons.satellite_alt_rounded)),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(child: _metricTile('ความเร็ว', speedValue, Icons.speed_rounded)),
                        const SizedBox(width: 10),
                        Expanded(child: _metricTile('ข้อมูลดิบ', gpsFresh ? 'สด' : 'รอสัญญาณ', Icons.data_usage_rounded)),
                      ],
                    ),
                    if (!gpsPositionFresh && gpsFresh) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFF4E5),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          'ยังไม่มีพิกัดใหม่ผ่านตัวกรอง กำลังคงพิกัดที่ยืนยันล่าสุด',
                          style: TextStyle(color: Colors.orange.shade900, fontSize: 11),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              elevation: 0,
              color: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.track_changes_rounded, color: scheme.primary, size: 20),
                        const SizedBox(width: 8),
                        const Text('ควบคุมการติดตาม', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _running
                          ? 'บริการ Native GPS ทำงาน${_started == null ? '' : ' · เริ่มมา ${_elapsed(DateTime.now().difference(_started!))}'}'
                          : 'เริ่มบริการเพื่อรับข้อมูล GNSS จากชิป GPS ของเครื่อง',
                      style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: _running ? scheme.error : scheme.primary,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
                        ),
                        onPressed: _serviceBusy ? null : _startStop,
                        icon: _serviceBusy
                            ? const SizedBox(width: 18, height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                            : Icon(_running ? Icons.stop_rounded : Icons.play_arrow_rounded),
                        label: Text(
                          _serviceBusy ? 'กำลังดำเนินการ…' : _running ? 'หยุดติดตาม GPS' : 'เริ่มติดตาม GPS',
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              elevation: 0,
              color: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('เครื่องมือ', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: () => _settings('location'),
                          icon: const Icon(Icons.location_on_outlined, size: 18),
                          label: const Text('ตั้งค่า GPS'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => _settings('app'),
                          icon: const Icon(Icons.tune_rounded, size: 18),
                          label: const Text('ตั้งค่าแอป'),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: _agpsBusy ? null : () => _runAgpsAction(reset: false),
                          icon: _agpsBusy
                              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Icon(Icons.satellite_alt_rounded, size: 18),
                          label: const Text('อัปเดต A-GPS'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _agpsBusy ? null : () => _runAgpsAction(reset: true),
                          icon: const Icon(Icons.restart_alt_rounded, size: 18),
                          label: const Text('Reset A-GPS'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(_agpsStatus, style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 11)),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            _detailSection(
              title: 'รายละเอียด GNSS',
              subtitle: 'คุณภาพสัญญาณและผลการกรองพิกัด',
              icon: Icons.satellite_alt_rounded,
              children: [
                _infoRow('สถานะรับข้อมูล', (_data['gpsSourceStatus'] ?? 'กำลังรอเริ่มบริการ').toString()),
                _infoRow('สถานะตัวกรอง', (_data['gpsAcceptedStatus'] ?? 'ยังไม่มีพิกัดผ่านตัวกรอง').toString()),
                _infoRow('อายุ Raw GNSS', _ageText()),
                _infoRow('อายุพิกัดที่ยืนยัน', _positionAgeText()),
                _infoRow('ดาวเทียมที่ใช้', _satelliteText()),
                _infoRow('C/N0 เฉลี่ย', _data['cn0MeanDbHz'] is num ? '${(_data['cn0MeanDbHz'] as num).toStringAsFixed(1)} dB-Hz' : 'N/A'),
                _infoRow('C/N0 สูงสุด', _data['cn0MaxDbHz'] is num ? '${(_data['cn0MaxDbHz'] as num).toStringAsFixed(1)} dB-Hz' : 'N/A'),
                _infoRow('ดาวเทียมสัญญาณดี', '${_data['satellitesStrong'] ?? 'N/A'} (C/N0 ≥25)'),
                _infoRow('Raw / ผ่าน / ปฏิเสธ', '$rawFixCount / $acceptedFixCount / $rejectedFixCount'),
                _infoRow('Accuracy ดิบ', _data['gpsRawAccuracy'] is num ? '±${(_data['gpsRawAccuracy'] as num).toStringAsFixed(1)} ม.' : 'N/A'),
                _infoRow('เวลา Fix แรก', _data['gpsTimeToFirstFixSeconds'] is num
                    ? '${(_data['gpsTimeToFirstFixSeconds'] as num).toStringAsFixed(1)} วินาที'
                    : _data['gpsAcquisitionSeconds'] is num
                        ? 'กำลังค้นหา ${(_data['gpsAcquisitionSeconds'] as num).toStringAsFixed(1)} วินาที'
                        : 'รอเริ่มติดตาม'),
                _infoRow('เหตุผลที่ปฏิเสธล่าสุด', (_data['gpsLastRejectReason'] ?? 'ยังไม่มีข้อมูล').toString()),
                _infoRow('Latitude', (_data['latitude'] ?? 'N/A').toString()),
                _infoRow('Longitude', (_data['longitude'] ?? 'N/A').toString()),
                _infoRow('Provider', (_data['provider'] ?? 'GPS_PROVIDER').toString()),
              ],
            ),
            const SizedBox(height: 10),
            _detailSection(
              title: 'เครือข่ายมือถือ',
              subtitle: 'ข้อมูล Cell และระดับสัญญาณวิทยุ',
              icon: Icons.signal_cellular_alt_rounded,
              children: [
                _infoRow('อุปกรณ์', (_data['device'] ?? 'กำลังอ่านข้อมูล…').toString()),
                _infoRow('ชนิดเครือข่าย', (_data['networkType'] ?? _data['network'] ?? 'กำลังอ่านข้อมูล…').toString()),
                _infoRow('สัญญาณมือถือ', dbm == null
                    ? (_data['phonePermissionGranted'] == false ? 'อนุญาตสิทธิ์โทรศัพท์ก่อน' : 'ยังอ่านค่าไม่ได้')
                    : '$dbm dBm'),
                _infoRow('ผู้ให้บริการ', (_data['carrier'] ?? 'ยังอ่านค่าไม่ได้').toString()),
                _infoRow('สถานะเซลล์', (_data['lteCellStatus'] ?? 'ยังไม่มีข้อมูล').toString()),
                _infoRow('CI', _radioValue('lteCi')),
                _infoRow('eNB ID : CID', '${_radioValue('lteEnbId')} : ${_radioValue('lteCid')}'),
                _infoRow('TAC', _radioValue('lteTac')),
                _infoRow('PCI', _radioValue('ltePci')),
                _infoRow('Bandwidth', _bandwidthText()),
                _infoRow('EARFCN', _radioValue('lteEarfcn')),
                _infoRow('RSSI', _radioValue('lteRssi', ' dBm')),
                _infoRow('RSRP', _radioValue('lteRsrp', ' dBm')),
                _infoRow('RSRQ', _radioValue('lteRsrq', ' dB')),
                _infoRow('SNR', _radioValue('lteSnr', ' dB')),
                _infoRow('TA', _radioValue('lteTa')),
              ],
            ),
            const SizedBox(height: 10),
            Card(
              elevation: 0,
              color: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              child: ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
                leading: Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(color: scheme.primary.withOpacity(0.10), borderRadius: BorderRadius.circular(13)),
                  child: Icon(Icons.system_update_alt_rounded, color: scheme.primary),
                ),
                title: const Text('อัปเดตแอป', style: TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(_updateText, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant)),
                trailing: TextButton(
                  onPressed: _checking ? null : _checkUpdate,
                  child: _checking
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('ตรวจสอบ'),
                ),
              ),
            ),
            const SizedBox(height: 10),
            _detailSection(
              title: 'ประวัติการทำงาน',
              subtitle: _logs.isEmpty ? 'ยังไม่มีเหตุการณ์ในเซสชันนี้' : '${_logs.length} เหตุการณ์ล่าสุด',
              icon: Icons.history_rounded,
              children: _logs.isEmpty
                  ? [const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('ยังไม่มีเหตุการณ์ในเซสชันนี้'))]
                  : _logs.take(10).map((entry) => _infoRow('เหตุการณ์', entry)).toList(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _metricTile(String label, String value, IconData icon) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      constraints: const BoxConstraints(minHeight: 82),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF1F5F5),
        borderRadius: BorderRadius.circular(15),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 11))),
            ],
          ),
          const SizedBox(height: 7),
          Text(value, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 124,
            child: Text(label, style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(value, textAlign: TextAlign.end,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
          ),
        ],
      ),
    );
  }

  Widget _detailSection({
    required String title,
    required String subtitle,
    required IconData icon,
    required List<Widget> children,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      color: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
        leading: Icon(icon, color: scheme.primary),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
        subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant)),
        children: children,
      ),
    );
  }

  String _radioValue(String key, [String suffix = '']) {
    final value = _data[key];
    if (value is! num) return 'N/A';
    return '${value.toString()}$suffix';
  }

  String _bandwidthText() {
    final value = _data['lteBandwidthKhz'];
    if (value is! num || value <= 0) return 'N/A';
    return '${(value / 1000).toStringAsFixed(1)} MHz';
  }

  String _satelliteText() {
    final visible = _data['satellites'];
    final used = _data['satellitesUsed'];
    if (visible is num && visible > 0) {
      return '${visible.toInt()} ดวง${used is num ? ' (ใช้ ${used.toInt()})' : ''}';
    }
    return (_data['satelliteStatus'] ?? 'กำลังค้นหาดาวเทียม…').toString();
  }

  String _ageText() {
    final value = _data['gpsRawAgeSeconds'] ?? _data['ageSeconds'];
    if (value is! num || !value.isFinite || value < 0) {
      return 'กำลังรอข้อมูล GPS';
    }
    final age = value.toDouble();
    final seconds = '${age.toStringAsFixed(1)} วินาที';
    if (age > 10) return '$seconds (ข้อมูลเก่า)';
    if (age > 5) return '$seconds (ล่าช้า)';
    if (age > 3) return '$seconds (เริ่มล่าช้า)';
    return seconds;
  }

  String _positionAgeText() {
    final value = _data['gpsPositionAgeSeconds'];
    if (value is! num || !value.isFinite || value < 0) return 'ยังไม่มีพิกัดที่ยืนยัน';
    final age = value.toDouble();
    final text = '${age.toStringAsFixed(1)} วินาที';
    if (age > 10) return '$text (พิกัดเก่า)';
    if (age > 3) return '$text (ไม่มีพิกัดใหม่ผ่านตัวกรอง)';
    return text;
  }

  String _elapsed(Duration d) { if(d.inSeconds<0)return '0 นาที'; if(d.inHours>0)return '${d.inHours} ชม. ${d.inMinutes%60} นาที'; return '${d.inMinutes} นาที'; }
}
