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
  @override Widget build(BuildContext context) {
    final accuracy = (_data['accuracy'] as num?)?.toDouble(); final dbm = _data['dbm'] as int?;
    final gpsScore = accuracy == null ? 0 : accuracy <= 5 ? 50 : accuracy <= 15 ? 35 : accuracy <= 30 ? 15 : 0;
    final gpsFresh = (_data['gpsRawFresh'] as bool?) ?? (_data['gpsFresh'] == true);
    final gpsPositionFresh = (_data['gpsPositionFresh'] as bool?) ?? gpsFresh;
    final rawAge = _data['gpsRawAgeSeconds'] ?? _data['ageSeconds'];
    final gpsAge = rawAge is num ? rawAge.toDouble() : null;
    final rawPositionAge = _data['gpsPositionAgeSeconds'];
    final positionAge = rawPositionAge is num ? rawPositionAge.toDouble() : null;
    final accuracyText = accuracy == null ||
            !accuracy.isFinite ||
            accuracy < 0
        ? 'N/A'
        : positionAge == null || positionAge > 10
            ? 'อายุพิกัดเก่า · ±${accuracy.toStringAsFixed(1)} ม.'
            : accuracy > 10
                ? 'คลาดเคลื่อน · ±${accuracy.toStringAsFixed(1)} ม.'
                : '±${accuracy.toStringAsFixed(1)} ม.';
    final gpsColor = !gpsFresh
        ? Colors.grey
        : !gpsPositionFresh
            ? Colors.orange
            : gpsScore >= 35
                ? Colors.green
                : gpsScore >= 15
                    ? Colors.orange
                    : Colors.red;
    final gpsStatus = !gpsFresh
        ? 'GNSS ขาดช่วง / รอข้อมูลดิบ'
        : !gpsPositionFresh
            ? 'GNSS สด · คงพิกัดที่ยืนยันล่าสุด'
            : gpsScore >= 35
                ? 'GPS อยู่ในเกณฑ์ดี'
                : gpsScore >= 15
                    ? 'GPS ควรเฝ้าระวัง'
                    : 'GPS ควรตรวจสอบ';

    return Scaffold(appBar: AppBar(title: const Text('GPS Net Monitor'), actions:[IconButton(onPressed:()=>_settings('app'), icon:const Icon(Icons.settings))]), body: ListView(padding: const EdgeInsets.all(16), children:[
      Card(color:gpsColor.withOpacity(.12), child: Padding(padding:const EdgeInsets.all(18), child:Row(children:[Icon(Icons.circle,color:gpsColor,size:20),const SizedBox(width:10),Expanded(child:Text(gpsStatus,style:Theme.of(context).textTheme.titleLarge)),Text(gpsPositionFresh ? '$gpsScore / 50' : (gpsFresh ? 'Anchor' : 'N/A'),style:Theme.of(context).textTheme.titleLarge)]))),
      _card('🛰️ GPS', [ 'สถานะ GPS: ${_data['gpsStatus'] ?? 'รอข้อมูล GPS'}',
        'อายุข้อมูล Raw GNSS: ${_ageText()}',
        'อายุพิกัดที่ผ่านตัวกรอง: ${_positionAgeText()}',
        'ดาวเทียม: ${_satelliteText()}',
        'C/N0 เฉลี่ย: ${_data['cn0MeanDbHz'] is num ? '${(_data['cn0MeanDbHz'] as num).toStringAsFixed(1)} dB-Hz' : 'N/A'}',
        'C/N0 สูงสุด: ${_data['cn0MaxDbHz'] is num ? '${(_data['cn0MaxDbHz'] as num).toStringAsFixed(1)} dB-Hz' : 'N/A'}',
        'ดาวเทียมสัญญาณดี (C/N0 ≥25): ${_data['satellitesStrong'] ?? 'N/A'}',
        'Raw / ผ่าน / ปฏิเสธ: ${_data['gpsRawFixCount'] ?? 0} / ${_data['gpsAcceptedFixCount'] ?? 0} / ${_data['gpsRejectedFixCount'] ?? 0}',
        'Accuracy ดิบล่าสุด: ${_data['gpsRawAccuracy'] is num ? '±${(_data['gpsRawAccuracy'] as num).toStringAsFixed(1)} ม.' : 'N/A'}',
        'เวลา Fix แรก: ${_data['gpsTimeToFirstFixSeconds'] is num ? '${(_data['gpsTimeToFirstFixSeconds'] as num).toStringAsFixed(1)} วินาที' : _data['gpsAcquisitionSeconds'] is num ? 'กำลังค้นหา ${(_data['gpsAcquisitionSeconds'] as num).toStringAsFixed(1)} วินาที' : 'รอเริ่มติดตาม'}',
        'เหตุผลที่ปฏิเสธล่าสุด: ${_data['gpsLastRejectReason'] ?? 'ยังไม่มีข้อมูล'}',
        'Accuracy: $accuracyText', 'ความเร็ว: ${_data['speedKmh'] == null ? 'N/A' : '${(_data['speedKmh'] as num).toStringAsFixed(1)} กม./ชม.'}', 'Latitude: ${_data['latitude'] ?? 'N/A'}', 'Longitude: ${_data['longitude'] ?? 'N/A'}', 'Provider: ${_data['provider'] ?? 'GPS_PROVIDER (กำลังรอ GNSS)'}', 'สถานะรับ GPS: ${_data['gpsSourceStatus'] ?? 'กำลังรอเริ่มบริการ'}', 'สถานะผ่านตัวกรอง: ${_data['gpsAcceptedStatus'] ?? 'ยังไม่มีพิกัดผ่านตัวกรอง'}' ]),
      _card('📶 สัญญาณมือถือ (ข้อมูลวิทยุ)', [
        'อุปกรณ์: ${_data['device'] ?? 'กำลังอ่านข้อมูล…'}',
        'ชนิดเครือข่าย: ${_data['networkType'] ?? _data['network'] ?? 'กำลังอ่านข้อมูล…'}',
        'สัญญาณ: ${dbm == null ? (_data['phonePermissionGranted'] == false ? 'อนุญาตสิทธิ์โทรศัพท์ก่อน' : 'ยังอ่านค่าไม่ได้') : '$dbm dBm'}',
        'ผู้ให้บริการ: ${(_data['carrier'] ?? '').toString().trim().isEmpty ? 'ยังอ่านค่าไม่ได้ (ตรวจ SIM/สิทธิ์โทรศัพท์)' : _data['carrier']}',
        'สถานะเซลล์: ${_data['lteCellStatus'] ?? 'ยังไม่มีข้อมูล'}',
        'CI: ${_radioValue('lteCi')}',
        'eNB ID : CID: ${_radioValue('lteEnbId')} : ${_radioValue('lteCid')}',
        'TAC: ${_radioValue('lteTac')}',
        'PCI: ${_radioValue('ltePci')}',
        'BW: ${_bandwidthText()}',
        'EARFCN: ${_radioValue('lteEarfcn')}',
        'RSSI: ${_radioValue('lteRssi', ' dBm')}',
        'RSRP: ${_radioValue('lteRsrp', ' dBm')}',
        'RSRQ: ${_radioValue('lteRsrq', ' dB')}',
        'SNR: ${_radioValue('lteSnr', ' dB')}',
        'TA: ${_radioValue('lteTa')}',
      ]),
      Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('สถานะบริการ: ${_running ? 'ทำงานเบื้องหลัง' : 'หยุดอยู่'}'),Text('เริ่มมา: ${_started == null ? 'ไม่ทราบ' : _elapsed(DateTime.now().difference(_started!))}'),const SizedBox(height:12),SizedBox(width:double.infinity,height:56,child:FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:_running?Colors.red:Colors.green),onPressed:(_serviceBusy)?null:_startStop,icon:(_serviceBusy)?const SizedBox(width:20,height:20,child:CircularProgressIndicator(strokeWidth:2)):Icon(_running?Icons.stop:Icons.play_arrow),label:Text((_serviceBusy)?'กำลังดำเนินการ…':_running?'⏹️ หยุดติดตาม':'▶️ เริ่มติดตาม')))]))),
      Wrap(spacing:8,runSpacing:8,children:[
        OutlinedButton.icon(onPressed:()=>_settings('location'),icon:const Icon(Icons.location_on),label:const Text('ตั้งค่า GPS')),
        OutlinedButton.icon(onPressed:()=>_settings('app'),icon:const Icon(Icons.battery_saver),label:const Text('ตั้งค่าแอป')),
        OutlinedButton.icon(onPressed:_checking?null:_checkUpdate,icon:const Icon(Icons.system_update),label:const Text('เช็คอัปเดต')),
        FilledButton.icon(onPressed:_agpsBusy?null:()=>_runAgpsAction(reset:false),icon:const Icon(Icons.satellite_alt),label:const Text('อัปเดต A-GPS')),
        OutlinedButton.icon(onPressed:_agpsBusy?null:()=>_runAgpsAction(reset:true),icon:const Icon(Icons.restart_alt),label:const Text('Reset A-GPS')),
      ]),
      Padding(padding:const EdgeInsets.symmetric(vertical:4),child:Text(_agpsStatus,style:const TextStyle(fontSize:12))),
      Padding(padding:const EdgeInsets.symmetric(vertical:8),child:Text(_updateText,style:const TextStyle(fontSize:12))),
      Text('📋 ประวัติวันนี้',style:Theme.of(context).textTheme.titleMedium), if(_logs.isEmpty) const Text('ยังไม่มีเหตุการณ์ในเซสชันนี้'), ..._logs.map((s)=>ListTile(dense:true,leading:const Icon(Icons.history),title:Text(s))),
    ]));
  }
  Widget _card(String title,List<String> lines)=>Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(title,style:const TextStyle(fontSize:18,fontWeight:FontWeight.bold)),const Divider(),...lines.map((s)=>Padding(padding:const EdgeInsets.symmetric(vertical:3),child:Text(s)))])));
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
