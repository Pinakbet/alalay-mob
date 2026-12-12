import 'package:flutter/material.dart';
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart'; 
import 'package:path_provider/path_provider.dart'; 
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'dart:io';
import 'dart:math' show Random;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;


// -------------------------------------------------------------
// BRAND COLORS (Alalay palette)
// -------------------------------------------------------------
class AppColors {
  AppColors._();

  // Primary brand colors (from the logo)
  static const Color navy = Color(0xFF082E4F);       // Trust & Text
  static const Color turquoise = Color(0xFF36ADAA);  // Care & Signal
  static const Color periwinkle = Color(0xFF698CC7); // Support & Tech (primary action color)

  // Secondary support colors
  static const Color softTeal = Color(0xFFE1F2F1);       // Highlights
  static const Color softPeriwinkle = Color(0xFFEAF0FA); // Info cards

  // UI neutrals
  static const Color softGray = Color(0xFFF5F7FA);       // Backgrounds
  static const Color textSecondary = Color(0xFF757575);  // Secondary text / icons
  static const Color textDeep = Color(0xFF333333);       // Body text

  // UI status colors
  static const Color success = Color(0xFF4CAF50);
  static const Color warning = Color(0xFFFF9800);
  static const Color error = Color(0xFFE53935);

  // Light tints derived from the status colors (banners, chips, borders)
  static const Color successSoft = Color(0xFFE6F4E6);
  static const Color successBorder = Color(0xFFAEDBB0);
  static const Color errorSoft = Color(0xFFFDEFEF);
  static const Color errorBorder = Color(0xFFF7C4C2);
  static const Color warningSoft = Color(0xFFFFF5E6);
  static const Color warningBorder = Color(0xFFFFD699);
}

final ValueNotifier<String?> globalLinkedPeerEmail = ValueNotifier(null);
final ValueNotifier<List<String>> globalLinkedCaregivers = ValueNotifier([]); // patient: every caregiver sharing their care
final ValueNotifier<bool> globalCaregiverLinked = ValueNotifier(true); // true until we hear otherwise

class InventoryItemModel {
  final String id;
  final String medicineName;
  final String unitLabel;
  final int quantity;
  final int lowStockThreshold;
  final int? compartment; // which dispenser compartment this medicine is loaded in (null = not loaded)

  InventoryItemModel({
    required this.id,
    required this.medicineName,
    required this.unitLabel,
    required this.quantity,
    required this.lowStockThreshold,
    this.compartment,
  });
}

final ValueNotifier<List<InventoryItemModel>> globalInventoryItems = ValueNotifier([]);
final ValueNotifier<Map<String, dynamic>?> globalDeviceInfo = ValueNotifier(null); // {id, online} of the paired dispenser

// ---- caregiver with several patients ----
class LinkedPatient {
  final String email;
  final String name;
  const LinkedPatient({required this.email, required this.name});

  // Falls back to the part of the email before the @ when no name was stored.
  String get label => name == email ? email.split('@').first : name;
}

final ValueNotifier<List<LinkedPatient>> globalLinkedPatients = ValueNotifier([]);
final ValueNotifier<String?> globalSelectedPatient = ValueNotifier(null); // email of the patient on screen
final ValueNotifier<Set<String>> globalPatientAlerts = ValueNotifier<Set<String>>(<String>{}); // patients needing attention (open request / due dose)
final ValueNotifier<List<MedicationTimerModel>> globalAllMedications = ValueNotifier([]); // every patient's doses (for alarms)
final ValueNotifier<String?> globalIncomingCallFrom = ValueNotifier(null); // name of the patient who is calling
final ValueNotifier<String?> globalIncomingCallPatient = ValueNotifier(null); // email of the patient who is calling

String selectedPatientLabel() {
  final sel = globalSelectedPatient.value;
  for (final p in globalLinkedPatients.value) {
    if (p.email == sel) return p.label;
  }
  return 'your patient';
}

// Greeting that follows the clock: morning until 12:00, afternoon until 18:00, evening after.
String timeGreeting([DateTime? now]) {
  final hour = (now ?? DateTime.now()).hour;
  if (hour < 12) return 'Good Morning';
  if (hour < 18) return 'Good Afternoon';
  return 'Good Evening';
}

// Shows the greeting (optionally with a name) and updates itself when the time of day changes.
class LiveGreeting extends StatefulWidget {
  final String? name;
  final TextStyle style;
  const LiveGreeting({super.key, this.name, required this.style});

  @override
  State<LiveGreeting> createState() => _LiveGreetingState();
}

class _LiveGreetingState extends State<LiveGreeting> {
  late String _greeting;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _greeting = timeGreeting();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) {
      final g = timeGreeting();
      if (mounted && g != _greeting) setState(() => _greeting = g);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.name;
    return Text(
      name == null ? '$_greeting!' : '$_greeting, $name!',
      style: widget.style,
    );
  }
}

// -------------------------------------------------------------
// NOTIFICATION PLUGIN & GLOBAL STATE ACTIONS
// -------------------------------------------------------------
final FlutterLocalNotificationsPlugin localNotificationsPlugin = FlutterLocalNotificationsPlugin();

void markMedicationAsTakenGlobal(String medicationId) {
  final currentList = List<MedicationTimerModel>.from(globalActiveMedications.value);
  final medIndex = currentList.indexWhere((item) => item.id == medicationId);
  
  if (medIndex != -1) {
    final med = currentList[medIndex];
    currentList.removeAt(medIndex);
    globalActiveMedications.value = currentList; 

    final newLog = HistoryLogModel(
      id: "${DateTime.now().millisecondsSinceEpoch}_med",
      icon: Icons.check_circle,
      title: med.medicineName,
      subtitle: 'Dosage: ${med.dosage}',
      timestamp: DateTime.now(),
      statusText: 'Completed',
    );
    globalHistoryLogs.value = [newLog, ...globalHistoryLogs.value];
    SyncService.instance.takeMedication(medicationId);
  }
}

void markActiveRequestsAsReceivedByCaregiver() {
  final current = List<PatientRequestModel>.from(globalActiveRequests.value);
  bool changed = false;
  final now = DateTime.now();
  for (int i = 0; i < current.length; i++) {
    if (current[i].receivedTimestamp == null && !current[i].isCaregiverSender) {
      current[i].receivedTimestamp = now;
      changed = true;
    }
  }
  if (changed) {
    globalActiveRequests.value = current;
  }
}

// -------------------------------------------------------------
// GLOBAL STATE & USER DATABASE
// -------------------------------------------------------------
class UserModel {
  final String email;
  final String password;
  final int roleIndex; // 0 = Caregiver, 1 = Patient
  final String name;
  final String age;
  final String gender;
  final String medicalCondition;
  final String emergencyContact;
  final String address;
  bool isVerified;

  UserModel({
    required this.email,
    required this.password,
    required this.roleIndex,
    required this.name,
    this.age = '',
    this.gender = '',
    this.medicalCondition = '',
    this.emergencyContact = '',
    this.address = '',
    this.isVerified = false,
  });
}

// Global avatar state for cross-role synchronization
final ValueNotifier<String?> globalCaregiverAvatar = ValueNotifier<String?>(null);
final ValueNotifier<String?> globalPatientAvatar = ValueNotifier<String?>(null);
// Name of "the other person" (a patient sees their caregiver's name here), used instead of an email address.
final ValueNotifier<String?> globalPeerName = ValueNotifier<String?>(null);

final List<UserModel> globalUserDatabase = [
  UserModel(
    email: 'caregiver@alalay.com',
    password: 'password123',
    roleIndex: 0,
    name: 'Mark',
    age: '35',
    gender: 'Male',
    medicalCondition: 'N/A',
    emergencyContact: '+1 987 654 321',
    address: '456 Caregiver Ave',
    isVerified: true,
  ),
  UserModel(
    email: 'patient@alalay.com',
    password: 'password123',
    roleIndex: 1,
    name: 'Anna',
    age: '28',
    gender: 'Female',
    medicalCondition: 'None',
    emergencyContact: '+1 234 567 890',
    address: '123 Health St, Care City',
    isVerified: true,
  ),
];

final ValueNotifier<UserModel?> globalCurrentUser = ValueNotifier(null);

class PatientRequestModel {
  final String id;
  final String type;
  final IconData icon;
  final String patientName;
  final DateTime timestamp;
  DateTime? receivedTimestamp;
  bool isAcknowledged;
  DateTime? acknowledgedTimestamp;
  bool isCompleted;
  DateTime? completedTimestamp;
  final String? audioPath;
  final bool isCaregiverSender;

  PatientRequestModel({
    required this.id,
    required this.type,
    required this.icon,
    required this.patientName,
    required this.timestamp,
    this.receivedTimestamp,
    this.isAcknowledged = false,
    this.acknowledgedTimestamp,
    this.isCompleted = false,
    this.completedTimestamp,
    this.audioPath,
    this.isCaregiverSender = false,
  });
}

class MedicationTimerModel {
  final String id;
  final String medicineName;
  final String dosage;
  final DateTime targetTime;
  final int? compartment; // 1 or 2 = auto-dispense from that compartment, null = give manually
  final bool isDispensed;
  final String? patientEmail; // which patient this dose is for
  final bool uncollected; // dispensed but not confirmed as taken in time
  final String status; // upcoming | due | dispensing | completed
  final DateTime? windowEnd; // the dose can be dispensed until this time (1 hour after its time)

  MedicationTimerModel({
    required this.id,
    required this.medicineName,
    required this.dosage,
    required this.targetTime,
    this.compartment,
    this.isDispensed = false,
    this.patientEmail,
    this.uncollected = false,
    this.status = 'upcoming',
    this.windowEnd,
  });
}

class HistoryLogModel {
  final String id;
  final IconData icon;
  final String title;
  final String subtitle;
  final DateTime timestamp;
  final String statusText;
  final String? patientName;
  final String? audioPath;

  HistoryLogModel({
    required this.id,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.timestamp,
    required this.statusText,
    this.patientName,
    this.audioPath,
  });
}

final ValueNotifier<List<PatientRequestModel>> globalActiveRequests = ValueNotifier([]);
final ValueNotifier<List<MedicationTimerModel>> globalActiveMedications = ValueNotifier([]);
final ValueNotifier<List<HistoryLogModel>> globalHistoryLogs = ValueNotifier([]);
final ValueNotifier<bool> globalIncomingCall = ValueNotifier(false);

// -------------------------------------------------------------
// SERVER SYNC (patient <-> caregiver through api_sync.php)
// -------------------------------------------------------------
// Outcome of asking the paired ESP32 to dispense a dose.
class DispenseResult {
  final bool ok;
  final bool uncertain; // the ESP32 took the command but never confirmed it
  final String message;

  const DispenseResult.success()
      : ok = true,
        uncertain = false,
        message = '';
  const DispenseResult.failed(this.message)
      : ok = false,
        uncertain = false;
  const DispenseResult.uncertain(this.message)
      : ok = false,
        uncertain = true;
}

const String kSyncUrl = 'https://darkgoldenrod-rat-110026.hostingersite.com/alalay/api_sync.php';

const List<IconData> _knownIcons = [
  Icons.water_drop_outlined,
  Icons.restaurant,
  Icons.medical_services_outlined,
  Icons.wc,
  Icons.tv,
  Icons.bed,
  Icons.phone,
  Icons.book,
  Icons.clean_hands,
  Icons.assist_walker,
  Icons.medication,
  Icons.local_cafe,
  Icons.mic,
  Icons.check_circle,
  Icons.alarm_add,
  Icons.qr_code_2,
  Icons.link_off,
];

// History rows written by the server itself carry no icon code, so pick one from the title.
IconData historyIconFor(String title, int code) {
  if (code != 0) return iconFromCode(code);
  final t = title.toLowerCase();
  if (t.contains('missed')) return Icons.warning_amber_rounded;
  if (t.contains('dispens')) return Icons.medication;
  if (t.contains('qr')) return Icons.qr_code_2;
  if (t.contains('access') || t.contains('linked') || t.contains('connected')) return Icons.link;
  return Icons.history;
}

IconData iconFromCode(int code) {
  for (final icon in _knownIcons) {
    if (icon.codePoint == code) return icon;
  }
  return Icons.help_outline;
}

// Voice clips are local files on the sender's phone and URLs on the receiver's.
Source audioSourceFor(String path) {
  return path.startsWith('http') ? UrlSource(path) : DeviceFileSource(path);
}

class SyncService {
  SyncService._();
  static final SyncService instance = SyncService._();

  Timer? _timer;
  String? _email;
  String _role = 'patient';
  String _name = '';
  int _inFlight = 0;
  int _version = 0;
  bool _polling = false;
  bool _firstLoad = true;
  final Set<String> _seenRequestIds = {};
  String _reqSig = '';
  String _medSig = '';
  String _histSig = '';
  String _invSig = '';
  String _devSig = '';
  String? _selectedPatient; // caregiver: the patient whose screens are showing
  final Map<String, Map<String, dynamic>> _bundles = {}; // caregiver: last data for every patient
  String _patientsSig = '';
  String _allMedsSig = '';
  String _alertsSig = '';
  String? _peerProfileFor; // whose name/picture is currently loaded as "the other person"
  final Map<String, int> _seenDeviceEvents = {}; // last dispenser event already shown, per patient

  bool get isActive => _email != null;

  void start({required String email, required int roleIndex, required String name}) {
    stop();
    _email = email.trim().toLowerCase();
    _role = roleIndex == 0 ? 'caregiver' : 'patient';
    _name = name;
    _firstLoad = true;
    if (_role == 'caregiver') MedicationDispatcher.instance.start();
    _poll();
    loadOwnProfile();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _poll());
  }

  void stop() {
    CallService.instance.hangUp(); // leave any call in progress (best effort)
    MedicationDispatcher.instance.stop();
    OutOfPillsAlarm.instance.stop();
    _timer?.cancel();
    _timer = null;
    _email = null;
    _inFlight = 0;
    _polling = false;
    _seenRequestIds.clear();
    _reqSig = '';
    _medSig = '';
    _histSig = '';
    globalActiveRequests.value = [];
    globalActiveMedications.value = [];
    globalHistoryLogs.value = [];
    globalInventoryItems.value = [];
    globalDeviceInfo.value = null;
    globalIncomingCall.value = false;
    globalLinkedPeerEmail.value = null;
    globalCaregiverLinked.value = true;
    _invSig = '';
    _devSig = '';
    _selectedPatient = null;
    _bundles.clear();
    _patientsSig = '';
    _allMedsSig = '';
    _alertsSig = '';
    globalLinkedPatients.value = [];
    globalSelectedPatient.value = null;
    globalPatientAlerts.value = <String>{};
    globalAllMedications.value = [];
    globalIncomingCallFrom.value = null;
    globalIncomingCallPatient.value = null;
    globalCaregiverAvatar.value = null; // never show the previous user's pictures to the next person
    globalPatientAvatar.value = null;
    globalPeerName.value = null;
    _peerProfileFor = null;
    _seenDeviceEvents.clear();
    globalLinkedCaregivers.value = [];
  }

  Future<Map<String, dynamic>?> _post(String action, [Map<String, dynamic> extra = const {}]) async {
    if (_email == null) return null;
    try {
      final res = await http
          .post(
            Uri.parse(kSyncUrl),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'action': action,
              'email': _email,
              'role': _role,
              'name': _name,
              if (_role == 'caregiver' && _selectedPatient != null) 'patient_email': _selectedPatient,
              ...extra,
            }),
          )
          .timeout(const Duration(seconds: 15));
      if (res.body.trim().isEmpty) return null;
      final data = jsonDecode(res.body);
      return data is Map<String, dynamic> ? data : null;
    } catch (e) {
      debugPrint('Sync error ($action): $e');
      return null;
    }
  }

  // Sends a change to the server, then refreshes shortly after.
  Future<Map<String, dynamic>?> _push(String action, [Map<String, dynamic> extra = const {}]) async {
    _version++;
    _inFlight++;
    try {
      return await _post(action, extra);
    } finally {
      _inFlight--;
      Future.delayed(const Duration(milliseconds: 300), _poll);
    }
  }

  Future<void> _poll() async {
    if (_email == null || _polling) return;
    _polling = true;
    final versionAtStart = _version;
    try {
      final data = await _post('get_state');
      if (_email == null || data == null) return;
      if (data['status'] == 'unlinked') {
        globalCaregiverLinked.value = false;
        globalActiveRequests.value = [];
        globalActiveMedications.value = [];
        globalHistoryLogs.value = [];
        globalInventoryItems.value = [];
        globalDeviceInfo.value = null;
        globalIncomingCall.value = false;
        globalLinkedPeerEmail.value = null;
        globalLinkedPatients.value = [];
        globalSelectedPatient.value = null;
        globalPatientAlerts.value = <String>{};
        globalAllMedications.value = [];
        globalIncomingCallFrom.value = null;
        _selectedPatient = null;
        _bundles.clear();
        _patientsSig = '';
        _allMedsSig = '';
        _alertsSig = '';
        _resetSliceSigs();
        return;
      }
      if (data['status'] != 'success') return;
      globalCaregiverLinked.value = true;
      // A local change happened while we were fetching: this snapshot is stale.
      if (_inFlight > 0 || versionAtStart != _version) return;
      _apply(data);
    } finally {
      _polling = false;
    }
  }

  // Manual refresh (pull down from the top of the caregiver dashboard): waits for any poll already running,
  // then fetches the latest state right away instead of waiting for the next 3-second tick.
  Future<void> refreshNow() async {
    if (_email == null) return;
    var waited = 0;
    while (_polling && waited < 50) {
      await Future.delayed(const Duration(milliseconds: 100));
      waited++;
    }
    await _poll();
  }

  DateTime? _dt(dynamic v) => v == null ? null : DateTime.parse(v as String).toLocal();

  void _apply(Map<String, dynamic> d) {
    if (_role == 'caregiver') {
      _applyCaregiver(d);
      return;
    }
    _applySlice(d, notifyNewRequests: true);

    final cg = ((d['caregivers'] as List?) ?? []).map((e) => e.toString()).toList();
    if (cg.join(',') != globalLinkedCaregivers.value.join(',')) globalLinkedCaregivers.value = cg;
    globalLinkedPeerEmail.value = d['linked_peer'] as String?;
    _loadPeerProfile(d['linked_peer'] as String?);
    _firstLoad = false;
  }

  void _resetSliceSigs() {
    _reqSig = '';
    _medSig = '';
    _histSig = '';
    _invSig = '';
    _devSig = '';
  }

  MedicationTimerModel _medFromJson(Map<String, dynamic> m, String? patientEmail) {
    return MedicationTimerModel(
      id: m['id'] as String,
      medicineName: m['medicine_name'] as String,
      dosage: m['dosage'] as String,
      targetTime: _dt(m['target_time'])!,
      compartment: m['compartment'] as int?,
      isDispensed: m['dispensed'] == true,
      patientEmail: patientEmail,
      uncollected: m['uncollected'] == true,
      status: (m['status'] ?? 'upcoming') as String,
      windowEnd: _dt(m['window_end']),
    );
  }

  // Puts ONE patient's data on the screens (a patient's own data, or the caregiver's selected patient).
  void _applySlice(Map<String, dynamic> d, {required bool notifyNewRequests}) {
    final rawReqs = (d['requests'] as List?) ?? [];
    final rawMeds = (d['medications'] as List?) ?? [];
    final rawHist = (d['history'] as List?) ?? [];
    final patientEmail = d['patient_email'] as String?;

    final reqSig = jsonEncode(rawReqs);
    if (reqSig != _reqSig) {
      _reqSig = reqSig;
      final reqs = rawReqs.map((e) {
        final m = e as Map<String, dynamic>;
        return PatientRequestModel(
          id: m['id'] as String,
          type: m['type'] as String,
          icon: iconFromCode(m['icon_code'] as int),
          patientName: m['sender_name'] as String,
          timestamp: _dt(m['created_at'])!,
          receivedTimestamp: _dt(m['received_at']),
          isAcknowledged: m['acknowledged_at'] != null,
          acknowledgedTimestamp: _dt(m['acknowledged_at']),
          isCompleted: m['completed_at'] != null,
          completedTimestamp: _dt(m['completed_at']),
          audioPath: m['audio_url'] as String?,
          isCaregiverSender: m['is_caregiver_sender'] == true,
        );
      }).toList();

      if (notifyNewRequests) {
        for (final r in reqs) {
          final isNew = _seenRequestIds.add(r.id);
          final incoming = _role == 'caregiver' ? !r.isCaregiverSender : r.isCaregiverSender;
          if (isNew && !_firstLoad && incoming) {
            _notifyIncoming(r);
          }
        }
      }
      globalActiveRequests.value = reqs;
    }

    final medSig = jsonEncode(rawMeds);
    if (medSig != _medSig) {
      _medSig = medSig;
      globalActiveMedications.value =
          rawMeds.map((e) => _medFromJson(e as Map<String, dynamic>, patientEmail)).toList();
    }

    final histSig = jsonEncode(rawHist);
    if (histSig != _histSig) {
      _histSig = histSig;
      globalHistoryLogs.value = rawHist.map((e) {
        final m = e as Map<String, dynamic>;
        return HistoryLogModel(
          id: m['id'] as String,
          icon: historyIconFor(m['title'] as String, m['icon_code'] as int),
          title: m['title'] as String,
          subtitle: m['subtitle'] as String,
          timestamp: _dt(m['created_at'])!,
          statusText: m['status_text'] as String,
          patientName: m['actor_name'] as String?,
          audioPath: m['audio_url'] as String?,
        );
      }).toList();
    }

    final rawInv = (d['inventory'] as List?) ?? [];
    final invSig = jsonEncode(rawInv);
    if (invSig != _invSig) {
      _invSig = invSig;
      globalInventoryItems.value = rawInv.map((e) {
        final m = e as Map<String, dynamic>;
        return InventoryItemModel(
          id: m['id'] as String,
          medicineName: m['medicine_name'] as String,
          unitLabel: m['unit_label'] as String,
          quantity: m['quantity'] as int,
          lowStockThreshold: m['low_stock_threshold'] as int,
          compartment: m['compartment'] as int?,
        );
      }).toList();
    }

    final rawDev = d['device'];
    final devSig = jsonEncode(rawDev);
    if (devSig != _devSig) {
      _devSig = devSig;
      globalDeviceInfo.value = rawDev == null ? null : Map<String, dynamic>.from(rawDev as Map);
    }
  }

  void _clearSlice() {
    globalActiveRequests.value = [];
    globalActiveMedications.value = [];
    globalHistoryLogs.value = [];
    globalInventoryItems.value = [];
    globalDeviceInfo.value = null;
    _resetSliceSigs();
  }

  // Caregiver: every linked patient arrives together. Alarms, notifications and calls cover ALL of
  // them; the screens show the selected patient only.
  void _applyCaregiver(Map<String, dynamic> d) {
    final raw = (d['patients'] as List?) ?? [];
    final patients = <LinkedPatient>[];
    final allMeds = <MedicationTimerModel>[];
    final alerts = <String>{};
    final outOfStock = <OutOfStockEntry>[];
    final medsSig = StringBuffer();
    String? ringingFrom;
    String? ringingEmail;
    final now = DateTime.now();

    _bundles.clear();

    for (final e in raw) {
      final b = e as Map<String, dynamic>;
      final pe = b['patient_email'] as String;
      final nm = ((b['patient_name'] as String?) ?? '').trim();
      final patient = LinkedPatient(email: pe, name: nm.isEmpty ? pe : nm);
      patients.add(patient);
      _bundles[pe] = b;

      // Dispenser reconnected / restarted: tell the caregiver (the first time it is seen is silent).
      final dev = b['device'];
      final ev = dev is Map ? dev['last_event'] : null;
      if (ev is Map) {
        final evId = (ev['id'] as num).toInt();
        final key = '$pe|${dev['id']}';
        final seen = _seenDeviceEvents[key];
        _seenDeviceEvents[key] = evId;
        if (seen != null && evId > seen) {
          _notifyRaw(
            ('dev_$key').hashCode,
            ev['event'] == 'reconnected' ? 'Dispenser back online' : 'Dispenser restarted',
            '${patient.label}: ${ev['details']}',
          );
        }
      }

      // Stock that has run out in a compartment, for every linked patient.
      for (final ie in (b['inventory'] as List?) ?? []) {
        final im = ie as Map<String, dynamic>;
        final qty = (im['quantity'] as num?)?.toInt() ?? 1;
        final comp = (im['compartment'] as num?)?.toInt();
        if (qty <= 0 && comp != null) {
          outOfStock.add(OutOfStockEntry(
            key: '$pe|${im['id']}',
            medicineName: (im['medicine_name'] as String?) ?? 'Medicine',
            patientLabel: patient.label,
            compartment: comp,
          ));
        }
      }

      final rawMeds = (b['medications'] as List?) ?? [];
      medsSig.write(jsonEncode(rawMeds));
      for (final me in rawMeds) {
        final med = _medFromJson(me as Map<String, dynamic>, pe);
        allMeds.add(med);
        if (!med.targetTime.isAfter(now)) alerts.add(pe); // a dose is due
      }

      for (final re in (b['requests'] as List?) ?? []) {
        final m = re as Map<String, dynamic>;
        final fromPatient = m['is_caregiver_sender'] != true;
        if (fromPatient && m['acknowledged_at'] == null && m['completed_at'] == null) alerts.add(pe);
        final isNew = _seenRequestIds.add(m['id'] as String);
        if (isNew && !_firstLoad && fromPatient) {
          _notifyRaw((m['id'] as String).hashCode, 'New request from ${m['sender_name']}', m['type'] as String);
        }
      }

      if (b['call_ringing'] == true && ringingFrom == null) {
        ringingFrom = patient.label;
        ringingEmail = pe;
      }
    }

    OutOfPillsAlarm.instance.update(outOfStock);

    final patientsSig = jsonEncode(patients.map((p) => [p.email, p.name]).toList());
    if (patientsSig != _patientsSig) {
      _patientsSig = patientsSig;
      globalLinkedPatients.value = patients;
    }

    if (_selectedPatient == null || !patients.any((p) => p.email == _selectedPatient)) {
      _selectedPatient = patients.isEmpty ? null : patients.first.email;
      _resetSliceSigs();
    }
    if (globalSelectedPatient.value != _selectedPatient) globalSelectedPatient.value = _selectedPatient;

    final allMedsSig = medsSig.toString();
    if (allMedsSig != _allMedsSig) {
      _allMedsSig = allMedsSig;
      globalAllMedications.value = allMeds;
    }

    final alertsSig = (alerts.toList()..sort()).join(',');
    if (alertsSig != _alertsSig) {
      _alertsSig = alertsSig;
      globalPatientAlerts.value = alerts;
    }

    // Say WHO is calling before flipping the flag that the incoming-call dialog listens to.
    if (ringingFrom != null) {
      globalIncomingCallFrom.value = ringingFrom;
      globalIncomingCallPatient.value = ringingEmail;
    }
    globalIncomingCall.value = ringingFrom != null;

    final selected = _selectedPatient == null ? null : _bundles[_selectedPatient];
    if (selected != null) {
      _applySlice(selected, notifyNewRequests: false);
    } else {
      _clearSlice();
    }

    _loadPeerProfile(_selectedPatient);
    _firstLoad = false;
  }

  // Caregiver picked another patient: show that patient's data right away.
  void selectPatient(String email) {
    if (_role != 'caregiver' || _selectedPatient == email) return;
    _selectedPatient = email;
    globalSelectedPatient.value = email;
    _resetSliceSigs();
    final b = _bundles[email];
    if (b != null) {
      _applySlice(b, notifyNewRequests: false);
    } else {
      _clearSlice();
    }
    _loadPeerProfile(email);
  }

  Future<void> _notifyRaw(int id, String title, String body) async {
    try {
      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          'request_channel',
          'Requests & Messages',
          channelDescription: 'New requests from patients or messages from the caregiver',
          importance: Importance.max,
          priority: Priority.high,
        ),
      );
      await localNotificationsPlugin.show(id: id, title: title, body: body, notificationDetails: details);
    } catch (e) {
      debugPrint('Notification error: $e');
    }
  }

  Future<void> _notifyIncoming(PatientRequestModel r) => _notifyRaw(
        r.id.hashCode,
        _role == 'caregiver' ? 'New request from ${r.patientName}' : 'Message from ${r.patientName}',
        r.type,
      );

  // ---------- profile (saved on the server) ----------
  ValueNotifier<String?> get _ownAvatar => _role == 'caregiver' ? globalCaregiverAvatar : globalPatientAvatar;
  ValueNotifier<String?> get _peerAvatar => _role == 'caregiver' ? globalPatientAvatar : globalCaregiverAvatar;

  // UserModel's fields are final, so changes are made by swapping in a new one.
  void _updateCurrentUser({
    String? name,
    String? age,
    String? gender,
    String? medicalCondition,
    String? emergencyContact,
    String? address,
  }) {
    final u = globalCurrentUser.value;
    if (u == null) return;
    globalCurrentUser.value = UserModel(
      email: u.email,
      password: u.password,
      roleIndex: u.roleIndex,
      isVerified: u.isVerified,
      name: name ?? u.name,
      age: age ?? u.age,
      gender: gender ?? u.gender,
      medicalCondition: medicalCondition ?? u.medicalCondition,
      emergencyContact: emergencyContact ?? u.emergencyContact,
      address: address ?? u.address,
    );
    if (name != null && name.isNotEmpty) _name = name; // requests and link codes use the saved name
  }

  // Called once after sign-in: brings back the saved details and picture.
  Future<void> loadOwnProfile() async {
    final r = await _post('get_profile');
    if (_email == null || r == null || r['status'] != 'success') return;
    final p = r['profile'];
    if (p is! Map) return; // nothing saved yet
    String text(String key) => (p[key] ?? '').toString();
    _updateCurrentUser(
      name: text('name').isNotEmpty ? text('name') : null,
      age: text('age'),
      gender: text('gender'),
      medicalCondition: text('medical_condition'),
      emergencyContact: text('emergency_contact'),
      address: text('address'),
    );
    final avatar = text('avatar');
    _ownAvatar.value = avatar.isEmpty ? null : avatar;
  }

  Future<bool> saveProfile({
    required String name,
    required String age,
    required String gender,
    required String medicalCondition,
    required String emergencyContact,
    required String address,
  }) async {
    final r = await _post('save_profile', {
      'name': name,
      'age': age,
      'gender': gender,
      'medical_condition': medicalCondition,
      'emergency_contact': emergencyContact,
      'address': address,
    });
    final ok = r != null && r['status'] == 'success';
    if (ok) {
      _updateCurrentUser(
        name: name,
        age: age,
        gender: gender,
        medicalCondition: medicalCondition,
        emergencyContact: emergencyContact,
        address: address,
      );
    }
    return ok;
  }

  Future<bool> saveAvatar(String base64Image) async {
    final r = await _post('save_avatar', {'avatar': base64Image});
    return r != null && r['status'] == 'success';
  }

  // The other person's picture: a caregiver sees the selected patient, a patient sees their caregiver.
  Future<void> _loadPeerProfile(String? peerEmail) async {
    if (peerEmail == _peerProfileFor) return;
    _peerProfileFor = peerEmail;
    if (peerEmail == null) {
      _peerAvatar.value = null;
      globalPeerName.value = null;
      return;
    }
    final r = await _post('get_peer_profile', {if (_role == 'caregiver') 'patient_email': peerEmail});
    if (_email == null || _peerProfileFor != peerEmail) return; // signed out or switched meanwhile
    if (r == null || r['status'] != 'success') {
      _peerProfileFor = null; // try again on the next sync
      return;
    }
    final p = r['profile'];
    final avatar = p is Map ? (p['avatar'] ?? '').toString() : '';
    _peerAvatar.value = avatar.isEmpty ? null : avatar;
    final peerName = p is Map ? (p['name'] ?? '').toString().trim() : '';
    globalPeerName.value = peerName.isEmpty ? null : peerName;
  }

  // ---------- voice calls ----------
  // The audio goes phone-to-phone (see CallService). These only ring the caregiver and carry the setup messages.
  Future<void> startCallRing() => _push('start_call');

  Future<void> endCallRing({String? patient}) =>
      _push('end_call', {if (patient != null) 'patient_email': patient});

  Future<void> sendCallSignal(String kind, Map<String, dynamic> payload, {String? patient}) =>
      _post('call_signal_send', {
        'kind': kind,
        'payload': jsonEncode(payload),
        if (patient != null) 'patient_email': patient,
      });

  Future<List<Map<String, dynamic>>> pollCallSignals(int afterId, {String? patient}) async {
    final r = await _post('call_signal_poll', {
      'after_id': afterId,
      if (patient != null) 'patient_email': patient,
    });
    if (r == null || r['status'] != 'success') return [];
    return ((r['signals'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  // ---------- actions used by the screens ----------
  Future<void> sendRequest(PatientRequestModel r, {String? audioFilePath}) async {
    String? audioB64;
    String audioExt = 'm4a';
    if (audioFilePath != null) {
      try {
        audioB64 = base64Encode(await File(audioFilePath).readAsBytes());
        audioExt = audioFilePath.toLowerCase().endsWith('.wav') ? 'wav' : 'm4a';
      } catch (e) {
        debugPrint('Could not read audio: $e');
      }
    }
    await _push('send_request', {
      'id': r.id,
      'type': r.type,
      'icon_code': r.icon.codePoint,
      if (audioB64 != null) 'audio_base64': audioB64,
      'audio_ext': audioExt,
    });
  }

  Future<void> acknowledgeRequest(PatientRequestModel r) => _push('ack_request', {
        'id': r.id,
        'type': r.type,
        'icon_code': r.icon.codePoint,
        'patient_name': r.patientName,
      });

  Future<void> completeRequest(PatientRequestModel r) => _push('complete_request', {
        'id': r.id,
        'type': r.type,
        'icon_code': r.icon.codePoint,
        'patient_name': r.patientName,
      });

  Future<void> cancelRequest(String id) => _push('cancel_request', {'id': id});

  Future<void> addMedication(MedicationTimerModel m, String subtitle) => _push('add_medication', {
        'id': m.id,
        'medicine_name': m.medicineName,
        'dosage': m.dosage,
        'target_time': m.targetTime.toUtc().toIso8601String(),
        'icon_code': Icons.alarm_add.codePoint,
        'subtitle': subtitle,
        'compartment': m.compartment,
      });

  // Which patient a dose belongs to (the caregiver may be looking at a different patient).
  String? _patientOfMed(String id) {
    for (final m in globalAllMedications.value) {
      if (m.id == id) return m.patientEmail;
    }
    return null;
  }

  void _dropMedLocally(String id) {
    globalAllMedications.value = globalAllMedications.value.where((m) => m.id != id).toList();
    _allMedsSig = '';
  }

  Future<void> deleteMedication(String id) {
    final p = _patientOfMed(id);
    _dropMedLocally(id);
    return _push('delete_medication', {'id': id, if (p != null) 'patient_email': p});
  }

  // ---------- dispenser ----------
  // true = this phone claimed the dose and should dispense it,
  // false = already dispensed/taken, null = could not reach the server.
  Future<bool?> claimDispense(String id, {String? patient}) async {
    final r = await _post('claim_dispense', {'id': id, if (patient != null) 'patient_email': patient});
    if (r == null || r['status'] != 'success') return null;
    return r['claimed'] == true;
  }

  // Sends a dispense command to the paired ESP32 and waits for it to confirm.
  Future<DispenseResult> dispense(int compartment, {String? patient}) async {
    final who = <String, dynamic>{if (patient != null) 'patient_email': patient};
    final r = await _post('dispense', {'compartment': compartment, ...who});
    if (r == null) return const DispenseResult.failed('Could not reach the server.');
    if (r['status'] != 'success') {
      return DispenseResult.failed((r['message'] ?? 'Dispense failed.').toString());
    }
    final commandId = r['command_id'];

    Future<String?> state() async {
      final s = await _post('dispense_status', {'command_id': commandId, ...who});
      return s != null && s['status'] == 'success' ? s['state'] as String? : null;
    }

    final deadline = DateTime.now().add(const Duration(seconds: 25));
    while (DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(seconds: 2));
      if (await state() == 'done') return const DispenseResult.success();
    }

    // Stop waiting. If the ESP32 never picked the command up, cancel it so it can't fire late.
    final c = await _post('cancel_dispense', {'command_id': commandId, ...who});
    if (c != null && c['cancelled'] == true) {
      return const DispenseResult.failed('The dispenser did not respond. Nothing was dispensed.');
    }
    // It was already picked up: give its confirmation a few more seconds.
    for (var i = 0; i < 3; i++) {
      await Future.delayed(const Duration(seconds: 2));
      if (await state() == 'done') return const DispenseResult.success();
    }
    return const DispenseResult.uncertain('The dispenser did not confirm. Check the compartment before trying again.');
  }

  // Returns null on success, otherwise a message to show the caregiver.
  Future<String?> pairDevice(String deviceId, String secret) async {
    final r = await _post('pair_device', {'device_id': deviceId, 'secret': secret, 'icon_code': Icons.medication.codePoint});
    Future.delayed(const Duration(milliseconds: 300), _poll);
    if (r == null) return 'Could not reach the server.';
    if (r['status'] != 'success') return (r['message'] ?? 'Could not pair.').toString();
    return null;
  }

  Future<void> unpairDevice() async {
    globalDeviceInfo.value = null;
    await _push('unpair_device', {'icon_code': Icons.link_off.codePoint});
  }

  Future<void> releaseDispense(String id, {String? patient}) =>
      _push('release_dispense', {'id': id, if (patient != null) 'patient_email': patient});

  // Records a confirmed dispense. The server also takes one dose out of stock and replies with what changed
  // ({'stock': {name, remaining, unit}} or stock: null when no inventory item matches).
  Future<Map<String, dynamic>?> logDispense(int compartment, {String? medicationId, String? patient}) => _push('log_dispense', {
        'compartment': compartment,
        'medication_id': medicationId,
        'icon_code': Icons.medication.codePoint,
        if (patient != null) 'patient_email': patient,
      });

  Future<void> takeMedication(String id) {
    final p = _patientOfMed(id);
    _dropMedLocally(id);
    return _push('take_medication', {
      'id': id,
      'icon_code': Icons.check_circle.codePoint,
      if (p != null) 'patient_email': p,
    });
  }

  // ---------- patient <-> caregiver linking ----------
  Future<Map<String, dynamic>?> requestLinkCode() => _post('get_link_code');

  Future<Map<String, dynamic>?> linkByCode(String code) async {
    final result = await _post('link_by_code', {'code': code, 'icon_code': Icons.qr_code_2.codePoint});
    if (result != null && result['status'] == 'success') {
      // Jump to the patient that was just added.
      final pe = result['patient_email'] as String?;
      if (pe != null) {
        _selectedPatient = pe;
        globalSelectedPatient.value = pe;
        _resetSliceSigs();
      }
    }
    Future.delayed(const Duration(milliseconds: 300), _poll);
    return result;
  }

  // Patient side: disconnect from the caregiver.
  Future<void> unlinkPeer() async {
    globalLinkedPeerEmail.value = null;
    await _push('unlink', {'icon_code': Icons.link_off.codePoint});
  }

  // Caregiver side: stop caring for ONE patient (the others stay linked).
  Future<void> unlinkPatient(String email) async {
    final remaining = globalLinkedPatients.value.where((p) => p.email != email).toList();
    globalLinkedPatients.value = remaining;
    _patientsSig = '';
    _bundles.remove(email);
    globalAllMedications.value = globalAllMedications.value.where((m) => m.patientEmail != email).toList();
    _allMedsSig = '';
    if (_selectedPatient == email) {
      _selectedPatient = remaining.isEmpty ? null : remaining.first.email;
      globalSelectedPatient.value = _selectedPatient;
      _resetSliceSigs();
      final b = _selectedPatient == null ? null : _bundles[_selectedPatient];
      if (b != null) {
        _applySlice(b, notifyNewRequests: false);
      } else {
        _clearSlice();
      }
    }
    if (remaining.isEmpty) globalCaregiverLinked.value = false;
    await _push('unlink', {'patient_email': email, 'icon_code': Icons.link_off.codePoint});
  }

  // ---------- schedules and QR dispensing ----------
  // Returns null on success, otherwise a message to show the caregiver.
  Future<String?> addSchedule(DateTime time, List<Map<String, dynamic>> items, String subtitle) async {
    final r = await _push('add_schedule', {
      'target_time': time.toUtc().toIso8601String(),
      'items': items,
      'subtitle': subtitle,
      'icon_code': Icons.alarm_add.codePoint,
    });
    if (r == null) return 'Could not reach the server.';
    if (r['status'] != 'success') return (r['message'] ?? 'Could not save the schedule.').toString();
    return null;
  }

  // The caregiver scans the QR code on the dispenser. The SERVER checks the schedule and the one-hour window,
  // then activates the dispenser for the medication(s) due.
  Future<Map<String, dynamic>?> scanDispenser(String tag) =>
      _push('scan_dispenser', {'tag': tag, 'icon_code': Icons.qr_code_2.codePoint});

  // Manual dispense from compartment 1 or 2 (bypasses the schedule). Waits for the dispenser to confirm.
  Future<DispenseResult> manualDispense(int compartment, int tablets) async {
    final r = await _post('manual_dispense', {'compartment': compartment, 'tablets': tablets});
    if (r == null) return const DispenseResult.failed('Could not reach the server.');
    if (r['status'] != 'success') return DispenseResult.failed((r['message'] ?? 'Dispense failed.').toString());
    final commandId = r['command_id'];

    Future<String?> state() async {
      final s = await _post('dispense_status', {'command_id': commandId});
      return s != null && s['status'] == 'success' ? s['state'] as String? : null;
    }

    final deadline = DateTime.now().add(Duration(seconds: 25 + 2 * tablets));
    while (DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(seconds: 2));
      if (await state() == 'done') return const DispenseResult.success();
    }
    final c = await _post('cancel_dispense', {'command_id': commandId});
    if (c != null && c['cancelled'] == true) {
      return const DispenseResult.failed('The dispenser did not respond. Nothing was dispensed.');
    }
    for (var i = 0; i < 3; i++) {
      await Future.delayed(const Duration(seconds: 2));
      if (await state() == 'done') return const DispenseResult.success();
    }
    return const DispenseResult.uncertain('The dispenser did not confirm. Check the compartment before trying again.');
  }

  Future<List<Map<String, dynamic>>> scheduleStatus(List<String> ids) async {
    final r = await _post('schedule_status', {'ids': ids});
    if (r == null || r['status'] != 'success') return [];
    return ((r['items'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  Future<String?> getPatientQr() async {
    final r = await _post('get_patient_qr');
    return (r != null && r['status'] == 'success') ? r['token'] as String : null;
  }

  // ---------- medicine tags (QR on each medicine) ----------
  Future<Map<String, dynamic>?> scanMedicine(String tag) => _post('scan_medicine', {'tag': tag});

  Future<void> verifyMedicine(String itemId) =>
      _push('verify_medicine', {'item_id': itemId, 'icon_code': Icons.check_circle.codePoint});

  Future<bool> requestMedicine(String itemId, int quantity) async {
    final r = await _push('request_medicine', {'item_id': itemId, 'quantity': quantity});
    return r != null && r['status'] == 'success';
  }

  // ---------- inventory ----------
  Future<Map<String, dynamic>?> addInventoryItem(String medicineName, String unitLabel, int quantity, int lowStockThreshold,
          {int? compartment}) =>
      _push('add_inventory_item', {
        'medicine_name': medicineName,
        'unit_label': unitLabel,
        'quantity': quantity,
        'low_stock_threshold': lowStockThreshold,
        'compartment': compartment,
      });

  // Tells the server which compartment a medicine is loaded in (null = take it out of the dispenser).
  Future<void> setInventoryCompartment(String id, int? compartment) =>
      _push('set_inventory_compartment', {'id': id, 'compartment': compartment});

  Future<void> addStock(String id, int amount) => _push('add_stock', {'id': id, 'amount': amount});

  Future<void> deleteInventoryItem(String id) => _push('delete_inventory_item', {'id': id});
}

// -------------------------------------------------------------
// VOICE CALLS (patient calls the caregiver; audio travels over WebRTC)
// -------------------------------------------------------------
// STUN helps two phones find each other. Phones on different mobile networks often ALSO need a
// TURN relay. If calls ring but never connect, fill these three in with a TURN service.
const String kTurnUrl = ''; // e.g. 'turn:turn.example.com:3478'
const String kTurnUsername = '';
const String kTurnPassword = '';

List<Map<String, dynamic>> callIceServers() => [
      {
        'urls': ['stun:stun.l.google.com:19302', 'stun:stun1.l.google.com:19302'],
      },
      if (kTurnUrl.isNotEmpty) {'urls': kTurnUrl, 'username': kTurnUsername, 'credential': kTurnPassword},
    ];

enum CallPhase { idle, calling, connecting, connected, ended }

class CallStatus {
  final CallPhase phase;
  final String peer; // who you are talking to
  final String? message; // why the call ended
  final DateTime? since; // when the call connected
  const CallStatus(this.phase, {this.peer = '', this.message, this.since});
}

class CallService {
  CallService._();
  static final CallService instance = CallService._();

  final ValueNotifier<CallStatus> status = ValueNotifier(const CallStatus(CallPhase.idle));
  final ValueNotifier<bool> muted = ValueNotifier(false);
  final ValueNotifier<bool> speakerOn = ValueNotifier(true);

  rtc.RTCPeerConnection? _pc;
  rtc.MediaStream? _localStream;
  Timer? _pollTimer;
  Timer? _ringTimeout;
  bool _polling = false;
  bool _isCaller = false;
  bool _remoteReady = false; // the other side's description has been applied
  int _lastSignalId = 0;
  String _session = '';
  String? _patientEmail; // caregiver: which patient this call is with
  final List<rtc.RTCIceCandidate> _pendingCandidates = [];

  bool get busy {
    final p = status.value.phase;
    return p == CallPhase.calling || p == CallPhase.connecting || p == CallPhase.connected;
  }

  void _reset() {
    _lastSignalId = 0;
    _session = '';
    _patientEmail = null;
    _remoteReady = false;
    _polling = false;
    _pendingCandidates.clear();
    muted.value = false;
  }

  Future<bool> _hasMic() async => (await Permission.microphone.request()).isGranted;

  // ---------- patient: start a call ----------
  Future<void> startCall(String peer) async {
    if (busy) return;
    _reset();
    _isCaller = true;
    _session = '${DateTime.now().millisecondsSinceEpoch}-${Random().nextInt(1 << 30)}';
    status.value = CallStatus(CallPhase.calling, peer: peer);

    if (!await _hasMic()) {
      await _end('Allow the microphone to make calls.', tellPeer: false);
      return;
    }
    // Ring the caregiver first (this also clears any old setup messages), then send the offer.
    await SyncService.instance.startCallRing();
    if (status.value.phase != CallPhase.calling) return; // cancelled meanwhile

    try {
      await _createPeer();
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      await SyncService.instance.sendCallSignal('offer', {'session': _session, 'sdp': offer.sdp, 'type': offer.type});
    } catch (e) {
      debugPrint('Call setup error: $e');
      await _end('Could not start the call.', tellPeer: false);
      return;
    }
    if (status.value.phase != CallPhase.calling) return;

    _startPolling();
    _ringTimeout = Timer(const Duration(seconds: 55), () {
      if (status.value.phase == CallPhase.calling) _end('No answer.', tellPeer: true);
    });
  }

  // ---------- caregiver: answer / decline ----------
  Future<void> answerCall(String patientEmail, String peer) async {
    if (busy) return;
    _reset();
    _isCaller = false;
    _patientEmail = patientEmail;
    status.value = CallStatus(CallPhase.connecting, peer: peer);

    if (!await _hasMic()) {
      await _end('Allow the microphone to answer calls.', tellPeer: true);
      return;
    }
    await SyncService.instance.endCallRing(patient: patientEmail); // stop the ringing

    // The patient's offer and connection details are waiting on the server.
    final signals = await SyncService.instance.pollCallSignals(0, patient: patientEmail);
    if (status.value.phase != CallPhase.connecting) return;

    Map<String, dynamic>? offer;
    var offerId = 0;
    for (final sig in signals) {
      if (sig['kind'] != 'offer') continue;
      final d = _decode(sig);
      if (d != null) {
        offer = d;
        offerId = sig['id'] as int;
      }
    }
    if (offer == null) {
      await _end('The caller already hung up.', tellPeer: false);
      return;
    }
    _session = offer['session'] as String? ?? '';
    final hungUp = signals.any((sig) {
      final d = _decode(sig);
      return sig['kind'] == 'hangup' && (sig['id'] as int) > offerId && d != null && _mine(d);
    });
    if (hungUp) {
      await _end('The caller already hung up.', tellPeer: false);
      return;
    }

    try {
      await _createPeer();
      await _pc!.setRemoteDescription(rtc.RTCSessionDescription(offer['sdp'] as String?, offer['type'] as String?));
      _remoteReady = true;
      for (final sig in signals) {
        if (sig['kind'] != 'candidate') continue;
        final d = _decode(sig);
        if (d != null) await _onCandidate(d);
        if ((sig['id'] as int) > _lastSignalId) _lastSignalId = sig['id'] as int;
      }
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      await SyncService.instance.sendCallSignal(
        'answer',
        {'session': _session, 'sdp': answer.sdp, 'type': answer.type},
        patient: patientEmail,
      );
    } catch (e) {
      debugPrint('Answer error: $e');
      await _end('Could not connect the call.', tellPeer: true);
      return;
    }
    for (final sig in signals) {
      if ((sig['id'] as int) > _lastSignalId) _lastSignalId = sig['id'] as int;
    }
    _startPolling();
  }

  Future<void> declineCall(String patientEmail) async {
    await SyncService.instance.endCallRing(patient: patientEmail);
    // '*' = applies to whatever call the patient is making right now.
    await SyncService.instance.sendCallSignal('hangup', {'session': '*', 'reason': 'declined'}, patient: patientEmail);
  }

  Future<void> hangUp() async {
    if (!busy) return;
    await _end('Call ended.', tellPeer: true);
  }

  // ---------- controls ----------
  void toggleMute() {
    muted.value = !muted.value;
    for (final t in _localStream?.getAudioTracks() ?? <rtc.MediaStreamTrack>[]) {
      t.enabled = !muted.value;
    }
  }

  void toggleSpeaker() {
    speakerOn.value = !speakerOn.value;
    rtc.Helper.setSpeakerphoneOn(speakerOn.value);
  }

  // ---------- WebRTC plumbing ----------
  Future<void> _createPeer() async {
    _pc = await rtc.createPeerConnection({'iceServers': callIceServers(), 'sdpSemantics': 'unified-plan'});
    _localStream = await rtc.navigator.mediaDevices.getUserMedia({'audio': true, 'video': false});
    for (final track in _localStream!.getAudioTracks()) {
      await _pc!.addTrack(track, _localStream!);
    }

    _pc!.onIceCandidate = (rtc.RTCIceCandidate c) {
      final text = c.candidate;
      if (text == null || text.isEmpty) return;
      SyncService.instance.sendCallSignal(
        'candidate',
        {'session': _session, 'candidate': text, 'sdpMid': c.sdpMid, 'sdpMLineIndex': c.sdpMLineIndex},
        patient: _patientEmail,
      );
    };

    _pc!.onConnectionState = (rtc.RTCPeerConnectionState state) {
      if (state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        if (status.value.phase != CallPhase.connected && busy) {
          _ringTimeout?.cancel();
          status.value = CallStatus(CallPhase.connected, peer: status.value.peer, since: DateTime.now());
        }
      } else if (state == rtc.RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _end('The call could not connect.', tellPeer: true);
      }
    };

    try {
      await rtc.Helper.setSpeakerphoneOn(speakerOn.value);
    } catch (_) {}
  }

  Map<String, dynamic>? _decode(Map<String, dynamic> sig) {
    try {
      final d = jsonDecode(sig['payload'] as String);
      return d is Map ? Map<String, dynamic>.from(d) : null;
    } catch (_) {
      return null;
    }
  }

  // Hang-ups and declines apply to this call, or to any call when marked '*'.
  bool _mine(Map<String, dynamic> d) => d['session'] == _session || d['session'] == '*';

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 1), (_) => _pollSignals());
  }

  Future<void> _pollSignals() async {
    if (_polling || !busy) return;
    _polling = true;
    try {
      final signals = await SyncService.instance.pollCallSignals(_lastSignalId, patient: _patientEmail);
      for (final sig in signals) {
        if (!busy) break;
        final id = sig['id'] as int;
        if (id > _lastSignalId) _lastSignalId = id;
        final d = _decode(sig);
        if (d == null) continue;
        switch (sig['kind']) {
          case 'answer':
            await _onAnswer(d);
            break;
          case 'candidate':
            await _onCandidate(d);
            break;
          case 'hangup':
            if (_mine(d)) {
              await _end(d['reason'] == 'declined' ? 'The call was declined.' : 'The call ended.', tellPeer: false);
            }
            break;
        }
      }
    } catch (e) {
      debugPrint('Call poll error: $e');
    } finally {
      _polling = false;
    }
  }

  Future<void> _onAnswer(Map<String, dynamic> d) async {
    if (!_isCaller || _remoteReady || d['session'] != _session || _pc == null) return;
    await _pc!.setRemoteDescription(rtc.RTCSessionDescription(d['sdp'] as String?, d['type'] as String?));
    _remoteReady = true;
    _ringTimeout?.cancel();
    if (status.value.phase == CallPhase.calling) {
      status.value = CallStatus(CallPhase.connecting, peer: status.value.peer);
    }
    for (final c in _pendingCandidates) {
      try {
        await _pc!.addCandidate(c);
      } catch (e) {
        debugPrint('Candidate error: $e');
      }
    }
    _pendingCandidates.clear();
  }

  Future<void> _onCandidate(Map<String, dynamic> d) async {
    if (d['session'] != _session || _pc == null) return;
    final c = rtc.RTCIceCandidate(d['candidate'] as String?, d['sdpMid'] as String?, d['sdpMLineIndex'] as int?);
    if (!_remoteReady) {
      _pendingCandidates.add(c); // can't be applied until the other side's description is set
      return;
    }
    try {
      await _pc!.addCandidate(c);
    } catch (e) {
      debugPrint('Candidate error: $e');
    }
  }

  Future<void> _closeMedia() async {
    try {
      for (final t in _localStream?.getTracks() ?? <rtc.MediaStreamTrack>[]) {
        await t.stop();
      }
    } catch (_) {}
    try {
      await _localStream?.dispose();
    } catch (_) {}
    try {
      await _pc?.close();
    } catch (_) {}
    _localStream = null;
    _pc = null;
  }

  Future<void> _end(String message, {required bool tellPeer}) async {
    final phase = status.value.phase;
    if (phase == CallPhase.idle || phase == CallPhase.ended) return;
    final peer = status.value.peer;
    final session = _session;
    final patientEmail = _patientEmail;
    final wasRinging = _isCaller && phase == CallPhase.calling;

    // Show "ended" straight away; the cleanup below can take a moment.
    status.value = CallStatus(CallPhase.ended, peer: peer, message: message);
    _pollTimer?.cancel();
    _ringTimeout?.cancel();
    await _closeMedia();
    _pendingCandidates.clear();
    _remoteReady = false;
    muted.value = false;

    if (tellPeer) {
      await SyncService.instance.sendCallSignal('hangup', {'session': session}, patient: patientEmail);
    }
    if (wasRinging) {
      await SyncService.instance.endCallRing(); // stop the caregiver's ringing
    }
    Future.delayed(const Duration(seconds: 3), () {
      if (status.value.phase == CallPhase.ended) status.value = const CallStatus(CallPhase.idle);
    });
  }
}

class CallScreen extends StatefulWidget {
  const CallScreen({super.key});

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  Timer? _tick;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    CallService.instance.status.addListener(_onStatus);
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {}); // keeps the call timer moving
    });
    _onStatus();
  }

  @override
  void dispose() {
    CallService.instance.status.removeListener(_onStatus);
    _tick?.cancel();
    super.dispose();
  }

  // When the call is over, show why for a moment, then leave this screen.
  void _onStatus() {
    final phase = CallService.instance.status.value.phase;
    if ((phase == CallPhase.ended || phase == CallPhase.idle) && !_closing) {
      _closing = true;
      if (mounted) setState(() {});
      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted) Navigator.of(context).pop();
      });
    }
  }

  String _statusText(CallStatus st) {
    switch (st.phase) {
      case CallPhase.calling:
        return 'Calling...';
      case CallPhase.connecting:
        return 'Connecting...';
      case CallPhase.connected:
        final d = DateTime.now().difference(st.since ?? DateTime.now());
        String two(int n) => n.toString().padLeft(2, '0');
        return '${two(d.inMinutes)}:${two(d.inSeconds % 60)}';
      case CallPhase.ended:
      case CallPhase.idle:
        return st.message ?? 'Call ended';
    }
  }

  Widget _roundButton({required IconData icon, required String label, required bool active, required VoidCallback onTap}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: onTap,
          customBorder: const CircleBorder(),
          child: Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: active ? Colors.white : AppColors.textDeep,
            ),
            child: Icon(icon, color: active ? AppColors.navy : Colors.white, size: 28),
          ),
        ),
        const SizedBox(height: 8),
        Text(label, style: const TextStyle(color: Colors.white70, fontSize: 12)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _closing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) CallService.instance.hangUp(); // back button = hang up
      },
      child: Scaffold(
        backgroundColor: AppColors.navy,
        body: SafeArea(
          child: ValueListenableBuilder<CallStatus>(
            valueListenable: CallService.instance.status,
            builder: (context, st, _) {
              final live = st.phase == CallPhase.calling ||
                  st.phase == CallPhase.connecting ||
                  st.phase == CallPhase.connected;
              return Column(
                children: [
                  const Spacer(flex: 2),
                  const CircleAvatar(
                    radius: 56,
                    backgroundColor: AppColors.navy,
                    child: Icon(Icons.person, size: 64, color: Colors.white70),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    st.peer.isEmpty ? 'Alalay call' : st.peer,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  Text(_statusText(st), style: const TextStyle(color: Colors.white70, fontSize: 16)),
                  const Spacer(flex: 3),
                  if (live)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        ValueListenableBuilder<bool>(
                          valueListenable: CallService.instance.muted,
                          builder: (context, muted, _) => _roundButton(
                            icon: muted ? Icons.mic_off : Icons.mic,
                            label: muted ? 'Unmute' : 'Mute',
                            active: muted,
                            onTap: CallService.instance.toggleMute,
                          ),
                        ),
                        ValueListenableBuilder<bool>(
                          valueListenable: CallService.instance.speakerOn,
                          builder: (context, on, _) => _roundButton(
                            icon: on ? Icons.volume_up : Icons.volume_down,
                            label: 'Speaker',
                            active: on,
                            onTap: CallService.instance.toggleSpeaker,
                          ),
                        ),
                      ],
                    ),
                  const SizedBox(height: 32),
                  if (live)
                    InkWell(
                      onTap: CallService.instance.hangUp,
                      customBorder: const CircleBorder(),
                      child: Container(
                        width: 72,
                        height: 72,
                        decoration: const BoxDecoration(shape: BoxShape.circle, color: AppColors.error),
                        child: const Icon(Icons.call_end, color: Colors.white, size: 34),
                      ),
                    ),
                  const SizedBox(height: 48),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// OUT-OF-PILLS ALARM (caregiver): sounds when a loaded compartment has run out
// -------------------------------------------------------------
// Watches the stock of EVERY linked patient. When a medicine that is loaded in a dispenser
// compartment reaches 0, the alarm loops and a notification is posted until the caregiver
// refills it (Add Stock) or taps "Silence alarm".
class OutOfStockEntry {
  final String key; // patient email + inventory id
  final String medicineName;
  final String patientLabel;
  final int compartment;
  const OutOfStockEntry({
    required this.key,
    required this.medicineName,
    required this.patientLabel,
    required this.compartment,
  });
}

class OutOfPillsAlarm {
  OutOfPillsAlarm._();
  static final OutOfPillsAlarm instance = OutOfPillsAlarm._();

  // Change this to use a different sound (must be listed under assets in pubspec.yaml).
  static const String soundAsset = 'sounds/freesound_community-beep-beep-43875.mp3';

  final ValueNotifier<List<OutOfStockEntry>> outOfStock = ValueNotifier([]);
  final ValueNotifier<bool> sounding = ValueNotifier(false);
  final AudioPlayer _player = AudioPlayer();
  final Set<String> _silenced = {};
  final Set<String> _notified = {};
  String _sig = '';

  int _notifId(String key) => 'out_of_pills|$key'.hashCode;

  // Called on every sync with everything that is currently out of stock.
  void update(List<OutOfStockEntry> entries) {
    final keys = entries.map((e) => e.key).toSet();

    // Refilled (or removed): dismiss its notification and re-arm it for the next time it runs out.
    for (final k in _notified.toList()) {
      if (!keys.contains(k)) {
        _notified.remove(k);
        localNotificationsPlugin.cancel(id: _notifId(k));
      }
    }
    _silenced.removeWhere((k) => !keys.contains(k));

    for (final e in entries) {
      if (_notified.add(e.key)) _notify(e);
    }

    final sig = (keys.toList()..sort()).join(',');
    if (sig != _sig) {
      _sig = sig;
      outOfStock.value = entries;
    }

    final shouldSound = entries.any((e) => !_silenced.contains(e.key));
    if (shouldSound && !sounding.value) {
      _startSound();
    } else if (!shouldSound && sounding.value) {
      _stopSound();
    }
  }

  // Stops the sound for what is empty right now. A different medicine running out later sounds again.
  void silence() {
    _silenced.addAll(outOfStock.value.map((e) => e.key));
    _stopSound();
  }

  void stop() {
    _stopSound();
    for (final k in _notified) {
      localNotificationsPlugin.cancel(id: _notifId(k));
    }
    _notified.clear();
    _silenced.clear();
    _sig = '';
    outOfStock.value = [];
  }

  Future<void> _startSound() async {
    sounding.value = true;
    try {
      await _player.setReleaseMode(ReleaseMode.loop);
      await _player.play(AssetSource(soundAsset));
    } catch (e) {
      debugPrint('Out-of-pills alarm sound error: $e');
    }
  }

  Future<void> _stopSound() async {
    sounding.value = false;
    try {
      await _player.stop();
    } catch (_) {}
  }

  Future<void> _notify(OutOfStockEntry e) async {
    try {
      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          'out_of_pills_channel',
          'Out of Pills',
          channelDescription: 'Alerts the caregiver when a dispenser compartment has run out of pills',
          importance: Importance.max,
          priority: Priority.high,
        ),
      );
      await localNotificationsPlugin.show(
        id: _notifId(e.key),
        title: 'Out of pills: ${e.medicineName}',
        body: 'Compartment ${e.compartment} for ${e.patientLabel} is empty. Please refill it.',
        notificationDetails: details,
      );
    } catch (err) {
      debugPrint('Notification error: $err');
    }
  }
}

// Red banner shown on the caregiver Home and Inventory screens while something is out of stock.
class OutOfPillsBanner extends StatelessWidget {
  const OutOfPillsBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final alarm = OutOfPillsAlarm.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([alarm.outOfStock, alarm.sounding]),
      builder: (context, _) {
        final items = alarm.outOfStock.value;
        if (items.isEmpty) return const SizedBox.shrink();
        final sounding = alarm.sounding.value;
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppColors.errorSoft,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.error, width: 1.5),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(sounding ? Icons.notifications_active : Icons.warning_amber_rounded, color: AppColors.error),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Out of pills',
                      style: TextStyle(color: AppColors.error, fontSize: 16, fontWeight: FontWeight.w800),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              for (final e in items)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '${e.medicineName} (${e.patientLabel}): compartment ${e.compartment} is empty. Refill it, then tap Add Stock in Inventory.',
                    style: const TextStyle(color: AppColors.textDeep, fontSize: 14),
                  ),
                ),
              if (sounding)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: alarm.silence,
                    icon: const Icon(Icons.volume_off),
                    label: const Text('Silence alarm'),
                    style: TextButton.styleFrom(foregroundColor: AppColors.error),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

// -------------------------------------------------------------
// MEDICATION REMINDERS (caregiver): alarm + notification for ALL patients, then scan the patient QR
// -------------------------------------------------------------
// Runs in the background for as long as the caregiver is signed in, so a dose that is due
// for a patient who is not on screen still sounds the alarm and dispenses.
class MedicationDispatcher {
  MedicationDispatcher._();
  static final MedicationDispatcher instance = MedicationDispatcher._();

  final Set<String> _reminded = {}; // schedule slots (patient + time) already announced
  final Set<String> _uncollectedNotified = {};
  final AudioPlayer _player = AudioPlayer();
  Timer? _ticker;
  bool _sounding = false;

  // Runs while the caregiver is signed in. When a schedule reaches its time it sounds the alarm and posts ONE
  // notification per patient and time, reminding the caregiver to scan the patient's QR code.
  // It never dispenses by itself: the server dispenses only after a QR scan, inside the one-hour window.
  void start() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void stop() {
    _ticker?.cancel();
    _ticker = null;
    _stopSound();
    for (final key in _reminded) {
      localNotificationsPlugin.cancel(id: key.hashCode);
    }
    _reminded.clear();
    _uncollectedNotified.clear();
  }

  String _who(String? email) {
    for (final p in globalLinkedPatients.value) {
      if (p.email == email) return p.label;
    }
    return 'your patient';
  }

  String _slotKey(MedicationTimerModel m) => '${m.patientEmail}|${m.targetTime.millisecondsSinceEpoch}';

  void _tick() {
    final meds = globalAllMedications.value;
    final now = DateTime.now();

    // Due = time reached, one-hour window still open, not dispensed yet.
    final slots = <String, List<MedicationTimerModel>>{};
    for (final med in meds) {
      final due = !now.isBefore(med.targetTime) && (med.status == 'upcoming' || med.status == 'due');
      final open = med.windowEnd == null || now.isBefore(med.windowEnd!);
      if (due && open) slots.putIfAbsent(_slotKey(med), () => []).add(med);
    }
    slots.forEach((key, list) {
      if (_reminded.add(key)) _remind(list);
    });

    // Slots that are no longer due (dispensed, missed or deleted): dismiss their notification.
    for (final key in _reminded.toList()) {
      if (!slots.containsKey(key)) {
        _reminded.remove(key);
        localNotificationsPlugin.cancel(id: key.hashCode);
      }
    }

    // Dispensed but not confirmed as taken in time: one urgent notification (the machine buzzes too).
    for (final med in meds) {
      if (med.uncollected && _uncollectedNotified.add(med.id)) {
        _notify(
          ('uncollected_${med.id}').hashCode,
          'Medicine not collected',
          '${med.medicineName} for ${_who(med.patientEmail)} was dispensed but not confirmed. Please check the tray.',
        );
      }
    }
    for (final id in _uncollectedNotified.toList()) {
      if (!meds.any((m) => m.id == id && m.uncollected)) {
        _uncollectedNotified.remove(id);
        localNotificationsPlugin.cancel(id: ('uncollected_$id').hashCode);
      }
    }

    // The alarm keeps sounding while any dose is waiting for a QR scan.
    final needsScan = slots.isNotEmpty;
    if (needsScan && !_sounding) {
      _startSound();
    } else if (!needsScan && _sounding) {
      _stopSound();
    }
  }

  void _remind(List<MedicationTimerModel> list) {
    final first = list.first;
    final who = _who(first.patientEmail);
    final names = list.map((m) => m.medicineName).join(', ');
    _notify(
      _slotKey(first).hashCode,
      'Time to give $who their medicine',
      '$names. Scan the QR code on the dispenser to dispense.',
    );
  }

  Future<void> _startSound() async {
    _sounding = true;
    try {
      await _player.setReleaseMode(ReleaseMode.loop);
      await _player.play(AssetSource('sounds/freesound_community-beep-beep-43875.mp3'));
    } catch (e) {
      debugPrint('Alarm sound error: $e');
    }
  }

  Future<void> _stopSound() async {
    _sounding = false;
    try {
      await _player.stop();
    } catch (_) {}
  }

  Future<void> _notify(int id, String title, String body) async {
    try {
      const details = NotificationDetails(
        android: AndroidNotificationDetails(
          'caregiver_medication_channel',
          'Medication Due (Caregiver)',
          channelDescription: 'Reminds the caregiver to scan the patient QR code when a medicine is due',
          importance: Importance.max,
          priority: Priority.high,
          fullScreenIntent: true,
        ),
      );
      await localNotificationsPlugin.show(id: id, title: title, body: body, notificationDetails: details);
    } catch (e) {
      debugPrint('Notification error: $e');
    }
  }
}

// -------------------------------------------------------------
// REUSABLE AVATAR WIDGET
// -------------------------------------------------------------
class CustomProfileAvatar extends StatelessWidget {
  final String? base64Image;
  final double radius;
  final double iconSize;

  const CustomProfileAvatar({
    super.key,
    required this.base64Image,
    this.radius = 32,
    this.iconSize = 40,
  });

  @override
  Widget build(BuildContext context) {
    if (base64Image != null && base64Image!.isNotEmpty) {
      return CircleAvatar(
        radius: radius,
        backgroundImage: MemoryImage(base64Decode(base64Image!)),
      );
    }
    return CircleAvatar(
      radius: radius,
      backgroundColor: AppColors.textSecondary,
      child: Icon(Icons.person, size: iconSize, color: Colors.white),
    );
  }
}

// -------------------------------------------------------------
// REAL-TIME HEADER COMPONENT
// -------------------------------------------------------------
class RealTimeHeader extends StatefulWidget {
  const RealTimeHeader({super.key});

  @override
  State<RealTimeHeader> createState() => _RealTimeHeaderState();
}

class _RealTimeHeaderState extends State<RealTimeHeader> {
  late String _timeString;
  late String _dateString;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _updateTime();
    _timer = Timer.periodic(const Duration(seconds: 1), (Timer t) => _updateTime());
  }

  void _updateTime() {
    final DateTime now = DateTime.now();
    if (mounted) {
      setState(() {
        int hour = now.hour % 12 == 0 ? 12 : now.hour % 12;
        String minute = now.minute.toString().padLeft(2, '0');
        String ampm = now.hour >= 12 ? 'PM' : 'AM';
        _timeString = "$hour:$minute $ampm";
        _dateString = "${_getMonth(now.month)} ${now.day}, ${now.year}";
      });
    }
  }

  String _getMonth(int month) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return months[month - 1];
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const Icon(Icons.access_time, size: 16, color: AppColors.textSecondary),
        const SizedBox(width: 6),
        Text(
          '$_dateString • $_timeString',
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}

// -------------------------------------------------------------
// VOICE RECORD MODAL (ANDROID & LINUX COMPATIBLE)
// -------------------------------------------------------------
class VoiceRecordModal extends StatefulWidget {
  const VoiceRecordModal({super.key});

  @override
  State<VoiceRecordModal> createState() => _VoiceRecordModalState();
}

class _VoiceRecordModalState extends State<VoiceRecordModal> {
  late final AudioRecorder _audioRecorder;
  late final AudioPlayer _audioPlayer;

  bool _isRecording = false;
  bool _isPlaying = false;
  String? _recordedFilePath;

  @override
  void initState() {
    super.initState();
    _audioRecorder = AudioRecorder();
    _audioPlayer = AudioPlayer();

    _audioPlayer.onPlayerComplete.listen((event) {
      if (mounted) setState(() => _isPlaying = false);
    });
  }

  @override
  void dispose() {
    _audioRecorder.dispose();
    _audioPlayer.dispose();
    super.dispose();
  }

  Future<void> _startRecording() async {
    bool hasPermission = false;
    if (Platform.isAndroid || Platform.isIOS) {
      final status = await Permission.microphone.request();
      hasPermission = status.isGranted;
    } else {
      hasPermission = await _audioRecorder.hasPermission();
    }

    if (!hasPermission) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Microphone permission denied.')),
        );
      }
      return;
    }

    final directory = await getTemporaryDirectory();
    final isLinux = Platform.isLinux;
    
    final extension = isLinux ? 'wav' : 'm4a';
    final encoder = isLinux ? AudioEncoder.wav : AudioEncoder.aacLc;
    final filePath = '${directory.path}/voice_req_${DateTime.now().millisecondsSinceEpoch}.$extension';

    await _audioRecorder.start(
      RecordConfig(encoder: encoder),
      path: filePath,
    );

    setState(() {
      _isRecording = true;
      _recordedFilePath = null;
    });
  }

  Future<void> _stopRecording() async {
    final path = await _audioRecorder.stop();
    setState(() {
      _isRecording = false;
      _recordedFilePath = path;
    });
  }

  Future<void> _togglePlayback() async {
    if (_recordedFilePath == null) return;

    if (_isPlaying) {
      await _audioPlayer.stop();
      setState(() => _isPlaying = false);
    } else {
      await _audioPlayer.play(DeviceFileSource(_recordedFilePath!));
      setState(() => _isPlaying = true);
    }
  }

  void _sendVoiceRequest() {
    if (_recordedFilePath == null) return;

    final user = globalCurrentUser.value;
    final isCaregiver = user?.roleIndex == 0;
    final senderName = user?.name ?? (isCaregiver ? 'Mark' : 'Anna');

    final newRequest = PatientRequestModel(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      type: isCaregiver ? 'Caregiver Voice Message' : 'Patient Voice Request',
      icon: Icons.mic,
      patientName: senderName,
      timestamp: DateTime.now(),
      audioPath: _recordedFilePath,
      isCaregiverSender: isCaregiver,
    );

    globalActiveRequests.value = [...globalActiveRequests.value, newRequest];
    SyncService.instance.sendRequest(newRequest, audioFilePath: _recordedFilePath);

    final newLog = HistoryLogModel(
      id: '${DateTime.now().millisecondsSinceEpoch}_voice',
      icon: Icons.mic,
      title: isCaregiver ? 'Voice Message Sent' : 'Voice Request Sent',
      subtitle: 'Audio clip attached',
      timestamp: DateTime.now(),
      statusText: 'Sent',
      patientName: senderName,
      audioPath: _recordedFilePath,
    );

    globalHistoryLogs.value = [newLog, ...globalHistoryLogs.value];

    Navigator.pop(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(isCaregiver ? 'Voice message sent to patient!' : 'Voice request sent to caregiver!'),
        backgroundColor: AppColors.success,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(24.0),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey[300],
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 20),
          const Text(
            'Record Voice Message',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            _isRecording
                ? 'Listening... Tap to stop'
                : (_recordedFilePath != null ? 'Preview your recording' : 'Tap mic to start recording'),
            style: const TextStyle(color: AppColors.textSecondary, fontSize: 14),
          ),
          const SizedBox(height: 28),

          GestureDetector(
            onTap: _isRecording ? _stopRecording : _startRecording,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _isRecording ? AppColors.error : AppColors.periwinkle,
                boxShadow: [
                  BoxShadow(
                    color: (_isRecording ? AppColors.error : AppColors.periwinkle).withValues(alpha: 0.3),
                    blurRadius: 20,
                    spreadRadius: _isRecording ? 10 : 2,
                  ),
                ],
              ),
              child: Icon(
                _isRecording ? Icons.stop : Icons.mic,
                color: Colors.white,
                size: 40,
              ),
            ),
          ),
          const SizedBox(height: 28),

          if (_recordedFilePath != null) ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: _togglePlayback,
                  icon: Icon(_isPlaying ? Icons.pause : Icons.play_arrow),
                  label: Text(_isPlaying ? 'Pause' : 'Play Preview'),
                ),
                const SizedBox(width: 12),
                IconButton(
                  onPressed: () {
                    setState(() {
                      _recordedFilePath = null;
                    });
                  },
                  icon: const Icon(Icons.delete_outline, color: AppColors.error),
                ),
              ],
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton(
                onPressed: _sendVoiceRequest,
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.success,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                child: const Text(
                  'Send Recording',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// App Entry Point
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const AndroidInitializationSettings initializationSettingsAndroid =
      AndroidInitializationSettings('@mipmap/ic_launcher');

  const LinuxInitializationSettings initializationSettingsLinux = 
      LinuxInitializationSettings(defaultActionName: 'Open notification');

  const InitializationSettings initializationSettings = InitializationSettings(
    android: initializationSettingsAndroid,
    linux: initializationSettingsLinux,
  );

  await localNotificationsPlugin.initialize(
    settings: initializationSettings, 
    onDidReceiveNotificationResponse: (NotificationResponse response) {
      if (response.actionId == 'mark_done' && response.payload != null) {
        markMedicationAsTakenGlobal(response.payload!); 
      }
    },
  );

  await localNotificationsPlugin
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.requestNotificationsPermission();

  runApp(const AlalayApp());
}

class AlalayApp extends StatelessWidget {
  const AlalayApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Alalay App',
      theme: ThemeData(
        primaryColor: AppColors.periwinkle,
        scaffoldBackgroundColor: AppColors.softGray,
        colorScheme: ColorScheme.fromSeed(seedColor: AppColors.periwinkle).copyWith(
          primary: AppColors.periwinkle,
          secondary: AppColors.turquoise,
          error: AppColors.error,
        ),
        fontFamily: 'Roboto',
        useMaterial3: true,
      ),
      home: const ChooseRoleScreen(),
    );
  }
}

// -------------------------------------------------------------
// ROLE SELECTION & LOGIN
// -------------------------------------------------------------
class ChooseRoleScreen extends StatefulWidget {
  const ChooseRoleScreen({super.key});

  @override
  State<ChooseRoleScreen> createState() => _ChooseRoleScreenState();
}

class _ChooseRoleScreenState extends State<ChooseRoleScreen> {
  int _selectedIndex = -1;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.softGray,
      body: SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 20.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Row(
                  children: [
                    Image.asset('assets/logo.png', width: 28, height: 28),
                    const SizedBox(width: 8),
                    const Text(
                      'ALALAY',
                      style: TextStyle(
                        color: AppColors.navy,
                        fontWeight: FontWeight.bold,
                        fontSize: 18,
                        letterSpacing: 1.0,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 40),
                const Text(
                  'Choose Your Role',
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w800,
                    color: AppColors.navy,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Welcome to ALALAY',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 16,
                    color: AppColors.textSecondary,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 36),
                
                RoleCard(
                  imagePath: 'assets/health.png', 
                  iconBackgroundColor: AppColors.periwinkle,
                  title: 'Caregiver',
                  description: 'I provide care and manage\nmedications for a loved one.',
                  isSelected: _selectedIndex == 0,
                  onTap: () => setState(() => _selectedIndex = 0),
                ),
                const SizedBox(height: 16),
                
                RoleCard(
                  imagePath: 'assets/profile.png', 
                  iconBackgroundColor: AppColors.turquoise,
                  title: 'Patient',
                  description: 'I want to track my health and stay\nconnected with my caregiver.',
                  isSelected: _selectedIndex == 1,
                  onTap: () => setState(() => _selectedIndex = 1),
                ),
                const SizedBox(height: 48),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _selectedIndex != -1
                        ? () {
                            globalCurrentUser.value = globalUserDatabase.firstWhere(
                              (u) => u.roleIndex == _selectedIndex,
                              orElse: () => globalUserDatabase[_selectedIndex],
                            );
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => SignInScreen(roleIndex: _selectedIndex),
                              ),
                            );
                          }
                        : null,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.periwinkle,
                      disabledBackgroundColor: const Color(0xFFD3D3D3),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(28),
                      ),
                      elevation: 0,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: const [
                        Text(
                          'Continue',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                        SizedBox(width: 8),
                        Icon(Icons.arrow_forward, color: Colors.white, size: 20),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class RoleCard extends StatelessWidget {
  final String imagePath;
  final Color iconBackgroundColor;
  final String title;
  final String description;
  final bool isSelected;
  final VoidCallback onTap;

  const RoleCard({
    super.key,
    required this.imagePath,
    required this.iconBackgroundColor,
    required this.title,
    required this.description,
    required this.isSelected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? AppColors.periwinkle : Colors.transparent,
            width: 2.5,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.04),
              blurRadius: 15,
              offset: const Offset(0, 5),
            ),
          ],
        ),
        child: Column(
          children: [
            Image.asset(
              imagePath,
              width: 56, 
              height: 56,
              fit: BoxFit.contain,
              errorBuilder: (context, error, stackTrace) {
                return Icon(Icons.image, color: iconBackgroundColor, size: 40);
              },
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: AppColors.navy,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              description,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 14,
                color: AppColors.textSecondary,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SignInScreen extends StatefulWidget {
  final int roleIndex;

  const SignInScreen({super.key, required this.roleIndex});

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final TextEditingController _emailController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  bool _passwordVisible = false;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _handleSignIn() async {
    final email = _emailController.text.trim();
    final password = _passwordController.text;

    if (email.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter both email and password.'),
          backgroundColor: AppColors.error,
        ),
      );
      return;
    }

    final url = Uri.parse('https://darkgoldenrod-rat-110026.hostingersite.com/alalay/api_login.php');

    try {
      final response = await http.post(
        url,
        headers: {"Content-Type": "application/json"},
        body: jsonEncode({
          "email": email,
          "password": password,
          "role": widget.roleIndex == 0 ? "caregiver" : "patient",
        }),
      );

      if (!mounted) return;

      if (response.body.trim().isNotEmpty) {
        final data = jsonDecode(response.body);
        
        if (data['status'] == 'success') {
          final loginEmail = email.toLowerCase();
          UserModel? known;
          for (final u in globalUserDatabase) {
            if (u.email.toLowerCase() == loginEmail) known = u;
          }
          final serverName = (data['name'] ?? data['full_name'] ?? '').toString().trim();
          final displayName = serverName.isNotEmpty
              ? serverName
              : (known?.name ?? loginEmail.split('@').first);
          globalCurrentUser.value = known ??
              UserModel(
                email: loginEmail,
                password: '',
                roleIndex: widget.roleIndex,
                name: displayName,
                isVerified: true,
              );
          SyncService.instance.start(
            email: loginEmail,
            roleIndex: widget.roleIndex,
            name: displayName,
          );

          Navigator.pushAndRemoveUntil(
            context,
            MaterialPageRoute(
              builder: (context) => widget.roleIndex == 1
                  ? const PatientMainScreen()
                  : const MainScreen(),
            ),
            (route) => false,
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(data['message'] ?? 'Invalid credentials.'),
              backgroundColor: AppColors.error,
            ),
          );
        }
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Connection failed: $e'),
          backgroundColor: AppColors.error,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.navy),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Image.asset('assets/logo.png', width: 48, height: 48),
                const SizedBox(height: 8),
                const Text(
                  'ALALAY',
                  style: TextStyle(
                    color: AppColors.navy,
                    fontWeight: FontWeight.bold,
                    fontSize: 20,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Welcome Back (${widget.roleIndex == 0 ? "Caregiver" : "Patient"})',
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w600,
                    color: AppColors.navy,
                  ),
                ),
                const SizedBox(height: 48),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Email Address',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: AppColors.navy,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                _buildInputField(
                  controller: _emailController,
                  prefixIcon: Icons.email_outlined,
                  hintText: 'Enter your email',
                ),
                const SizedBox(height: 24),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Password',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: AppColors.navy,
                      ),
                    ),
                    GestureDetector(
                      onTap: () {},
                      child: const Text(
                        'Forgot Password?',
                        style: TextStyle(
                          color: AppColors.navy,
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _buildInputField(
                  controller: _passwordController,
                  prefixIcon: Icons.lock_outline,
                  hintText: 'Enter your password',
                  obscureText: !_passwordVisible,
                  suffixIcon: IconButton(
                    icon: Icon(
                      _passwordVisible ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                      color: AppColors.textSecondary,
                    ),
                    onPressed: () {
                      setState(() {
                        _passwordVisible = !_passwordVisible;
                      });
                    },
                  ),
                ),
                const SizedBox(height: 48),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _handleSignIn,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.periwinkle,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(28),
                      ),
                      elevation: 0,
                    ),
                    child: const Text(
                      'Sign In',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Text(
                      "Don't have an account?",
                      style: TextStyle(
                        fontSize: 14,
                        color: AppColors.textSecondary,
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) => AccountRequestScreen(roleIndex: widget.roleIndex),
                          ),
                        );
                      },
                      child: const Text(
                        'Request Account',
                        style: TextStyle(
                          color: AppColors.navy,
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInputField({
    required TextEditingController controller,
    required IconData prefixIcon,
    required String hintText,
    bool obscureText = false,
    Widget? suffixIcon,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.softGray,
        borderRadius: BorderRadius.circular(16.0),
        border: Border.all(color: Colors.grey[200]!),
      ),
      child: TextField(
        controller: controller,
        obscureText: obscureText,
        decoration: InputDecoration(
          prefixIcon: Icon(prefixIcon, color: AppColors.textSecondary),
          hintText: hintText,
          hintStyle: const TextStyle(color: AppColors.textSecondary, fontSize: 14),
          border: InputBorder.none,
          contentPadding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 16.0),
          suffixIcon: suffixIcon,
        ),
      ),
    );
  }
}

class AccountRequestScreen extends StatefulWidget {
  final int roleIndex;

  const AccountRequestScreen({super.key, this.roleIndex = 0});

  @override
  State<AccountRequestScreen> createState() => _AccountRequestScreenState();
}

class _AccountRequestScreenState extends State<AccountRequestScreen> {
  final TextEditingController _emailController = TextEditingController();
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  void _submitRequest() async {
    if (_formKey.currentState?.validate() ?? false) {
      final newEmail = _emailController.text.trim().toLowerCase();
      final roleText = widget.roleIndex == 0 ? "caregiver" : "patient";
      
      final url = Uri.parse('https://darkgoldenrod-rat-110026.hostingersite.com/alalay/api_request_account.php');

      try {
        final response = await http.post(
          url,
          headers: {"Content-Type": "application/json"},
          body: jsonEncode({
            "full_name": newEmail.split('@').first,
            "email": newEmail,
            "role": roleText,
          }),
        );

        if (!mounted) return; 

        if (response.body.trim().isNotEmpty) {
          final data = jsonDecode(response.body);
          if (data['status'] == 'success') {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('$roleText account requested!'),
                backgroundColor: AppColors.success,
              ),
            );
            Navigator.pop(context);
          } else {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(data['message']),
                backgroundColor: AppColors.error,
              ),
            );
          }
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Server returned an empty response.'),
              backgroundColor: AppColors.error,
            ),
          );
        }
      } catch (e) {
        if (!mounted) return; 
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Connection failed: $e'),
            backgroundColor: AppColors.error,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final roleText = widget.roleIndex == 0 ? "Caregiver" : "Patient";

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.navy),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24.0),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Image.asset('assets/logo.png', width: 48, height: 48),
                const SizedBox(height: 8),
                const Text(
                  'ALALAY',
                  style: TextStyle(
                    color: AppColors.navy,
                    fontWeight: FontWeight.bold,
                    fontSize: 20,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Create $roleText Account',
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w600,
                    color: AppColors.navy,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'This account will strictly be registered under $roleText role.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 13,
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 36),

                _buildFieldLabel('Email Address'),
                TextFormField(
                  controller: _emailController,
                  keyboardType: TextInputType.emailAddress,
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) return 'Please enter your email';
                    if (!RegExp(r'^[\w-\.]+@([\w-]+\.)+[\w-]{2,4}$').hasMatch(value.trim())) {
                      return 'Please enter a valid email address';
                    }
                    return null;
                  },
                  decoration: _inputDecoration(
                    hintText: 'Enter your email',
                    prefixIcon: Icons.email_outlined,
                  ),
                ),
                const SizedBox(height: 36),

                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _submitRequest,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.periwinkle,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(28),
                      ),
                      elevation: 0,
                    ),
                    child: const Text(
                      'Request account',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFieldLabel(String label) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6.0),
        child: Text(
          label,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: AppColors.navy,
          ),
        ),
      ),
    );
  }

  InputDecoration _inputDecoration({required String hintText, required IconData prefixIcon}) {
    return InputDecoration(
      prefixIcon: Icon(prefixIcon, color: AppColors.textSecondary),
      hintText: hintText,
      hintStyle: const TextStyle(color: AppColors.textSecondary, fontSize: 14),
      filled: true,
      fillColor: AppColors.softGray,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 16.0),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16.0),
        borderSide: BorderSide(color: Colors.grey[200]!),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16.0),
        borderSide: BorderSide(color: Colors.grey[200]!),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16.0),
        borderSide: const BorderSide(color: AppColors.periwinkle),
      ),
    );
  }
}

// -------------------------------------------------------------
// CAREGIVER MAIN NAVIGATION SCREEN
// -------------------------------------------------------------
class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _currentIndex = 0;

  final List<Widget> _screens = [
    const CaregiverDashboardScreen(),
    const CaregiverInventoryScreen(),
    const CareGiverHistoryScreen(),
    const ProfileScreen(),
  ];

  @override
  void initState() {
    super.initState();
    globalIncomingCall.addListener(_onIncomingCall);
  }

  @override
  void dispose() {
    globalIncomingCall.removeListener(_onIncomingCall);
    super.dispose();
  }

  bool _incomingDialogOpen = false;
  BuildContext? _incomingDialogContext;

  void _onIncomingCall() async {
    if (!mounted) return;
    if (globalIncomingCall.value) {
      final phase = CallService.instance.status.value.phase;
      final onCall = phase == CallPhase.calling || phase == CallPhase.connecting || phase == CallPhase.connected;
      if (_incomingDialogOpen || onCall) return; // already ringing on screen, or already on a call
      _incomingDialogOpen = true;

      const AndroidNotificationDetails androidDetails = AndroidNotificationDetails(
        'call_channel',
        'Incoming Call Notification',
        channelDescription: 'Notifies caregiver during incoming calls from patient',
        importance: Importance.max,
        priority: Priority.high,
        fullScreenIntent: true,
      );
      const NotificationDetails platformChannelSpecifics = NotificationDetails(android: androidDetails);

      await localNotificationsPlugin.show(
        id: 999,
        title: 'Incoming Call',
        body: '${globalIncomingCallFrom.value ?? 'Your patient'} is calling you...',
        notificationDetails: platformChannelSpecifics,
      );

      // The patient may have hung up while the notification was showing.
      if (!mounted || !globalIncomingCall.value) {
        localNotificationsPlugin.cancel(id: 999);
        _incomingDialogOpen = false;
        return;
      }
      _showIncomingCallDialog();
    } else if (_incomingDialogOpen) {
      // The patient hung up (or it timed out) before anyone answered.
      localNotificationsPlugin.cancel(id: 999);
      final ctx = _incomingDialogContext;
      if (ctx != null && ctx.mounted && (ModalRoute.of(ctx)?.isCurrent ?? false)) {
        Navigator.of(ctx).pop();
      }
      _incomingDialogOpen = false;
    }
  }

  void _showIncomingCallDialog() {
    final patientEmail = globalIncomingCallPatient.value;
    final callerLabel = globalIncomingCallFrom.value ?? 'Your patient';

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        _incomingDialogContext = dialogContext;
        return Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
          backgroundColor: AppColors.navy,
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppColors.success.withValues(alpha: 0.15),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.phone_in_talk,
                    color: AppColors.success,
                    size: 40,
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  'Incoming Call',
                  style: TextStyle(color: Colors.white70, fontSize: 14, fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 6),
                Text(
                  callerLabel,
                  style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 20),
                ValueListenableBuilder<String?>(
                  valueListenable: globalPatientAvatar,
                  builder: (context, avatar, child) {
                    return CustomProfileAvatar(
                      base64Image: avatar,
                      radius: 40,
                      iconSize: 48,
                    );
                  },
                ),
                const SizedBox(height: 32),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    ElevatedButton.icon(
                      onPressed: () {
                        localNotificationsPlugin.cancel(id: 999);
                        Navigator.pop(dialogContext);
                        if (patientEmail != null) CallService.instance.declineCall(patientEmail);
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Call declined.'),
                            backgroundColor: AppColors.error,
                          ),
                        );
                      },
                      icon: const Icon(Icons.call_end, color: Colors.white, size: 20),
                      label: const Text('Decline'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.error,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                        ),
                      ),
                    ),
                    ElevatedButton.icon(
                      onPressed: () {
                        localNotificationsPlugin.cancel(id: 999);
                        Navigator.pop(dialogContext);
                        if (patientEmail == null) return;
                        CallService.instance.answerCall(patientEmail, callerLabel);
                        Navigator.push(context, MaterialPageRoute(builder: (_) => const CallScreen()));
                      },
                      icon: const Icon(Icons.call, color: Colors.white, size: 20),
                      label: const Text('Answer'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.success,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(30),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    ).then((_) {
      _incomingDialogOpen = false;
      _incomingDialogContext = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _buildAppBar(),
      body: Column(
        children: [
          if (_currentIndex != 3) const PatientSelectorBar(),
          Expanded(child: IndexedStack(index: _currentIndex, children: _screens)),
        ],
      ),
      bottomNavigationBar: _buildBottomNavigationBar(),
    );
  }

  PreferredSizeWidget _buildAppBar() {
    return AppBar(
      backgroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
      title: Row(
        children: [
          Image.asset('assets/logo.png', width: 28, height: 28),
          const SizedBox(width: 8),
          const Text(
            'ALALAY (Caregiver)',
            style: TextStyle(
              color: AppColors.navy,
              fontWeight: FontWeight.bold,
              fontSize: 18,
              letterSpacing: 1.2,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomNavigationBar() {
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: Colors.grey.shade200)),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _buildNavItem(icon: Icons.home_outlined, label: 'Home', index: 0),
            _buildNavItem(icon: Icons.inventory_2_outlined, label: 'Inventory', index: 1),
            _buildNavItem(icon: Icons.history, label: 'History', index: 2),
            _buildNavItem(icon: Icons.person_outline, label: 'Profile', index: 3),
          ],
        ),
      ),
    );
  }

  Widget _buildNavItem({
    required IconData icon,
    required String label,
    required int index,
  }) {
    bool isActive = _currentIndex == index;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          _currentIndex = index;
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: isActive ? AppColors.softPeriwinkle : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              color: isActive ? AppColors.navy : AppColors.textSecondary,
              size: 24,
            ),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                color: isActive ? AppColors.navy : AppColors.textSecondary,
                fontSize: 10,
                fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// PATIENT MAIN SCREEN
// -------------------------------------------------------------
class PatientMainScreen extends StatefulWidget {
  const PatientMainScreen({super.key});

  @override
  State<PatientMainScreen> createState() => _PatientMainScreenState();
}

class _PatientMainScreenState extends State<PatientMainScreen> {
  int _currentIndex = 0;

  final List<Widget> _screens = [
    const DashboardScreen(),
    const RequestStatusScreen(),
    const HistoryScreen(),
    const ProfileScreen(),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _buildAppBar(),
      body: IndexedStack(index: _currentIndex, children: _screens),
      bottomNavigationBar: _buildBottomNavigationBar(),
    );
  }

  PreferredSizeWidget _buildAppBar() {
    return AppBar(
      backgroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
      title: Row(
        children: [
          Image.asset('assets/logo.png', width: 28, height: 28),
          const SizedBox(width: 8),
          const Text(
            'ALALAY (Patient)',
            style: TextStyle(
              color: AppColors.navy,
              fontWeight: FontWeight.bold,
              fontSize: 18,
              letterSpacing: 1.2,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomNavigationBar() {
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: Colors.grey.shade200)),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _buildNavItem(icon: Icons.home_outlined, label: 'Home', index: 0),
            _buildNavItem(icon: Icons.list_alt, label: 'Requests', index: 1),
            _buildNavItem(icon: Icons.history, label: 'History', index: 2),
            _buildNavItem(icon: Icons.person_outline, label: 'Profile', index: 3),
          ],
        ),
      ),
    );
  }

  Widget _buildNavItem({
    required IconData icon,
    required String label,
    required int index,
  }) {
    bool isActive = _currentIndex == index;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          _currentIndex = index;
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: isActive ? AppColors.softPeriwinkle : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              color: isActive ? AppColors.navy : AppColors.textSecondary,
              size: 24,
            ),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                color: isActive ? AppColors.navy : AppColors.textSecondary,
                fontSize: 11,
                fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// PATIENT DASHBOARD SCREEN
// -------------------------------------------------------------
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class CustomRequest {
  String title;
  IconData icon;

  CustomRequest({required this.title, required this.icon});
}

class _DashboardScreenState extends State<DashboardScreen> {
  final List<CustomRequest> _requests = [
    CustomRequest(title: 'Water', icon: Icons.water_drop_outlined),
    CustomRequest(title: 'Food', icon: Icons.restaurant),
    CustomRequest(title: 'Medicine', icon: Icons.medical_services_outlined),
    CustomRequest(title: 'Bathroom', icon: Icons.wc),
  ];

  final List<IconData> _availableIcons = [
    Icons.water_drop_outlined,
    Icons.restaurant,
    Icons.medical_services_outlined,
    Icons.wc,
    Icons.tv,
    Icons.bed,
    Icons.phone,
    Icons.book,
    Icons.clean_hands,
    Icons.assist_walker,
    Icons.medication,
    Icons.local_cafe,
  ];

  void _sendRequestToCaregiver(String title, IconData icon) {
    final patientName = globalCurrentUser.value?.name ?? 'Anna';

    final newRequest = PatientRequestModel(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      type: title,
      icon: icon,
      patientName: patientName,
      timestamp: DateTime.now(),
    );

    globalActiveRequests.value = [...globalActiveRequests.value, newRequest];
    SyncService.instance.sendRequest(newRequest);

    final newLog = HistoryLogModel(
      id: "${DateTime.now().millisecondsSinceEpoch}_req",
      icon: icon,
      title: '$title Request',
      subtitle: 'Sent to Caregiver',
      timestamp: DateTime.now(),
      statusText: 'Sent',
      patientName: patientName,
    );
    globalHistoryLogs.value = [newLog, ...globalHistoryLogs.value];

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Request for "$title" sent to Caregiver!'),
        backgroundColor: AppColors.success,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const LiveGreeting(
            style: TextStyle(
              color: AppColors.periwinkle,
              fontSize: 22,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 6),
          const RealTimeHeader(),
          const SizedBox(height: 24),
          
          ValueListenableBuilder<List<MedicationTimerModel>>(
            valueListenable: globalActiveMedications,
            builder: (context, activeMeds, child) {
              // Only doses still waiting for the caregiver's QR scan (not ones already dispensed).
              final shown = activeMeds.where((m) => m.status == 'upcoming' || m.status == 'due').toList();
              if (shown.isEmpty) return const SizedBox.shrink();
              return Column(
                children: [
                  ...shown.map((med) => PatientMedicationCountdownCard(medication: med)),
                  const SizedBox(height: 20),
                ],
              );
            },
          ),

          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              crossAxisSpacing: 16,
              mainAxisSpacing: 16,
              childAspectRatio: 1.1,
            ),
            itemCount: _requests.length + 1,
            itemBuilder: (context, index) {
              if (index == _requests.length) {
                return _buildAddCard();
              }
              return _buildGridCard(
                title: _requests[index].title,
                icon: _requests[index].icon,
                onTap: () => _sendRequestToCaregiver(
                  _requests[index].title,
                  _requests[index].icon,
                ),
                onDelete: () {
                  setState(() {
                    _requests.removeAt(index);
                  });
                },
              );
            },
          ),
          const SizedBox(height: 24),
          SizedBox(
            width: double.infinity,
            height: 56,
            child: ElevatedButton.icon(
              onPressed: () {
                showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  builder: (context) => const VoiceRecordModal(),
                );
              },
              icon: const Icon(Icons.mic, size: 24, color: Colors.white),
              label: const Text(
                'Record Voice Request',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.periwinkle,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                elevation: 2,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGridCard({
    required String title,
    required IconData icon,
    required VoidCallback onDelete,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.grey.shade200),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.03),
              blurRadius: 8,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Stack(
          children: [
            Align(
              alignment: Alignment.center,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: const BoxDecoration(
                      color: AppColors.softPeriwinkle,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(icon, size: 32, color: AppColors.periwinkle),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    title,
                    style: const TextStyle(
                      color: AppColors.periwinkle,
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
            Positioned(
              top: 4,
              right: 4,
              child: IconButton(
                icon: Icon(
                  Icons.remove_circle_outline,
                  color: AppColors.error,
                  size: 20,
                ),
                onPressed: onDelete,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAddCard() {
    return GestureDetector(
      onTap: () => _showAddDialog(),
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.softGray,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: AppColors.periwinkle.withValues(alpha: 0.3),
            style: BorderStyle.solid,
            width: 2,
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: const [
            Icon(Icons.add, size: 32, color: AppColors.periwinkle),
            SizedBox(height: 12),
            Text(
              'Add Custom',
              style: TextStyle(
                color: AppColors.periwinkle,
                fontWeight: FontWeight.bold,
                fontSize: 15,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showAddDialog() {
    final TextEditingController titleController = TextEditingController();
    IconData selectedIcon = _availableIcons.first;

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: Colors.white,
              title: const Text('Add Custom Request'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: titleController,
                      decoration: const InputDecoration(
                        labelText: 'Label Name (e.g. Toilet)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Text('Select Icon:'),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: _availableIcons.map((icon) {
                        final isSelected = icon == selectedIcon;
                        return GestureDetector(
                          onTap: () {
                            setDialogState(() {
                              selectedIcon = icon;
                            });
                          },
                          child: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? AppColors.periwinkle
                                  : Colors.grey.shade100,
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              icon,
                              color: isSelected ? Colors.white : AppColors.textSecondary,
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  onPressed: () {
                    if (titleController.text.trim().isNotEmpty) {
                      setState(() {
                        _requests.add(
                          CustomRequest(
                            title: titleController.text.trim(),
                            icon: selectedIcon,
                          ),
                        );
                      });
                      Navigator.pop(context);
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.periwinkle,
                    foregroundColor: Colors.white,
                  ),
                  child: const Text('Add'),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class PatientMedicationCountdownCard extends StatefulWidget {
  final MedicationTimerModel medication;

  const PatientMedicationCountdownCard({super.key, required this.medication});

  @override
  State<PatientMedicationCountdownCard> createState() => _PatientMedicationCountdownCardState();
}

class _PatientMedicationCountdownCardState extends State<PatientMedicationCountdownCard> {
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;
  bool _hasAlarmTriggered = false;
  final AudioPlayer _audioPlayer = AudioPlayer();

  void _triggerAlarm() async {
    if (!_hasAlarmTriggered) {
      _hasAlarmTriggered = true;
      await _audioPlayer.setReleaseMode(ReleaseMode.loop);
      await _audioPlayer.play(AssetSource('sounds/freesound_community-beep-beep-43875.mp3'));

      // No "mark done" action here: only the caregiver can confirm a dose was given.
      const AndroidNotificationDetails androidDetails = AndroidNotificationDetails(
        'medication_channel',
        'Medication Reminders',
        importance: Importance.max,
        priority: Priority.high,
      );

      const NotificationDetails platformChannelSpecifics = NotificationDetails(
        android: androidDetails,
      );

      await localNotificationsPlugin.show(
        id: widget.medication.id.hashCode,
        title: 'Medicine Due!',
        body: 'Time to take ${widget.medication.medicineName} (${widget.medication.dosage})',
        notificationDetails: platformChannelSpecifics,
        payload: widget.medication.id,
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _updateRemainingTime();
    
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      _updateRemainingTime();
    });
  }

  void _updateRemainingTime() {
    final now = DateTime.now();
    final difference = widget.medication.targetTime.difference(now);

    if (mounted) {
      setState(() {
        if (difference.isNegative || difference == Duration.zero) {
          _remaining = Duration.zero;
          _triggerAlarm();
          _countdownTimer?.cancel();
        } else {
          _remaining = difference;
        }
      });
    }
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _audioPlayer.dispose();
    localNotificationsPlugin.cancel(id: widget.medication.id.hashCode);
    super.dispose();
  }

  String _formatTimeOfDay(DateTime time) {
    int hour = time.hour;
    String minute = time.minute.toString().padLeft(2, '0');
    String ampm = hour >= 12 ? 'PM' : 'AM';
    hour = hour % 12;
    if (hour == 0) hour = 12;
    return '$hour:$minute $ampm';
  }

  @override
  Widget build(BuildContext context) {
    final minutes = _remaining.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = _remaining.inSeconds.remainder(60).toString().padLeft(2, '0');
    final hours = _remaining.inHours.toString().padLeft(2, '0');
    final isOverdue = _remaining == Duration.zero;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: isOverdue ? AppColors.errorSoft : AppColors.softPeriwinkle,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: isOverdue ? AppColors.error : AppColors.periwinkle,
          width: 2,
        ),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.medication,
                    color: isOverdue ? AppColors.error : AppColors.periwinkle,
                    size: 28,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Medication Due',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                      color: isOverdue ? AppColors.error : AppColors.periwinkle,
                    ),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: isOverdue ? AppColors.error : AppColors.periwinkle,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  isOverdue ? 'DUE NOW' : 'SCHEDULED',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 10,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Scheduled for: ${_formatTimeOfDay(widget.medication.targetTime)}',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: isOverdue ? AppColors.error : AppColors.periwinkle,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            isOverdue ? '00:00:00' : '$hours:$minutes:$seconds',
            style: TextStyle(
              fontSize: 38,
              fontWeight: FontWeight.w900,
              letterSpacing: 2,
              color: isOverdue ? AppColors.error : AppColors.navy,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '${widget.medication.medicineName} (${widget.medication.dosage})',
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: AppColors.textDeep,
            ),
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: isOverdue ? AppColors.error : AppColors.periwinkle),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.hourglass_top,
                  size: 18,
                  color: isOverdue ? AppColors.error : AppColors.periwinkle,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    isOverdue ? 'Waiting for your caregiver to give this dose' : 'Your caregiver will confirm once given',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: isOverdue ? AppColors.error : AppColors.periwinkle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// REQUEST STATUS SCREEN (PATIENT SIDE - CAREGIVER ALWAYS AVAILABLE)
// -------------------------------------------------------------
class RequestStatusScreen extends StatelessWidget {
  const RequestStatusScreen({super.key});

  String _formatTime(DateTime date) {
    int hour = date.hour;
    String minute = date.minute.toString().padLeft(2, '0');
    String ampm = hour >= 12 ? 'PM' : 'AM';
    hour = hour % 12 == 0 ? 12 : hour % 12;
    return '$hour:$minute $ampm';
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<PatientRequestModel>>(
      valueListenable: globalActiveRequests,
      builder: (context, requests, child) {
        final activeRequest = requests.isNotEmpty ? requests.last : null;

        final sentTime = activeRequest != null ? _formatTime(activeRequest.timestamp) : '';

        final receivedTimeText = activeRequest?.receivedTimestamp != null
            ? _formatTime(activeRequest!.receivedTimestamp!)
            : 'Pending';

        final acceptedStatusText = (activeRequest?.isAcknowledged ?? false)
            ? (activeRequest!.acknowledgedTimestamp != null
                ? 'Accepted (${_formatTime(activeRequest.acknowledgedTimestamp!)})'
                : 'Accepted')
            : 'Pending';

        final completedStatusText = (activeRequest?.isCompleted ?? false)
            ? (activeRequest!.completedTimestamp != null
                ? 'Completed (${_formatTime(activeRequest.completedTimestamp!)})'
                : 'Completed')
            : 'Pending arrival';

        return SingleChildScrollView(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Request Status',
                style: TextStyle(
                  color: AppColors.navy,
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                activeRequest != null
                    ? 'Tracking your request for "${activeRequest.type}"'
                    : 'No active request currently pending.',
                style: const TextStyle(color: AppColors.textSecondary, fontSize: 14),
              ),
              const SizedBox(height: 20),

              if (activeRequest != null) ...[
                _buildCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Timeline',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                      ),
                      const SizedBox(height: 20),
                      _buildTimelineItem(
                        Icons.send,
                        'Request Sent',
                        sentTime,
                        isActive: true,
                        hasLine: true,
                      ),
                      _buildTimelineItem(
                        activeRequest.receivedTimestamp != null
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        'Received',
                        receivedTimeText,
                        isActive: activeRequest.receivedTimestamp != null,
                        hasLine: true,
                      ),
                      _buildTimelineItem(
                        activeRequest.isAcknowledged
                            ? Icons.check_circle
                            : Icons.circle_outlined,
                        'Accepted',
                        acceptedStatusText,
                        isActive: activeRequest.isAcknowledged,
                        hasLine: true,
                        isSmallIcon: !activeRequest.isAcknowledged,
                      ),
                      _buildTimelineItem(
                        activeRequest.isCompleted
                            ? Icons.check_circle
                            : Icons.check_circle_outline,
                        'Completed',
                        completedStatusText,
                        isActive: activeRequest.isCompleted,
                        hasLine: false,
                        isGreyText: !activeRequest.isCompleted,
                      ),
                      if (activeRequest.audioPath != null) ...[
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            onPressed: () {
                              final player = AudioPlayer();
                              player.play(audioSourceFor(activeRequest.audioPath!));
                            },
                            icon: const Icon(Icons.play_arrow, color: Colors.white),
                            label: const Text('Play Voice Message', style: TextStyle(color: Colors.white)),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.periwinkle,
                            ),
                          ),
                        )
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 20),
              ] else ...[
                _buildCard(
                  child: Row(
                    children: const [
                      Icon(Icons.info_outline, color: AppColors.periwinkle),
                      SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'You have no active requests. You can still reach out to your caregiver anytime below.',
                          style: TextStyle(color: AppColors.textDeep, fontSize: 14),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
              ],

              // ASSIGNED CAREGIVER & CALL BUTTON (ALWAYS VISIBLE)
              _buildCard(
                child: Column(
                  children: [
                    const Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'ASSIGNED CAREGIVER',
                        style: TextStyle(
                          color: AppColors.textSecondary,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 1.0,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    ValueListenableBuilder<String?>(
                      valueListenable: globalCaregiverAvatar,
                      builder: (context, caregiverImage, child) {
                        return Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: AppColors.periwinkle,
                              width: 2,
                            ),
                          ),
                          child: CustomProfileAvatar(
                            base64Image: caregiverImage,
                            radius: 36,
                            iconSize: 48,
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 12),
                    ValueListenableBuilder<String?>(
                      valueListenable: globalLinkedPeerEmail,
                      builder: (context, peerEmail, _) {
                        return Text(
                          peerEmail ?? 'Not linked yet',
                          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                        );
                      },
                    ),
                    const SizedBox(height: 24),
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: ElevatedButton.icon(
                        onPressed: () {
                          final caregiver = globalLinkedPeerEmail.value;
                          if (caregiver == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('No caregiver is linked yet. Link one in Profile first.'),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                            return;
                          }
                          // Show the caregiver's name on the call screen (the part before the @ if no name is saved).
                          final savedName = globalPeerName.value;
                          final callLabel = (savedName != null && savedName.isNotEmpty)
                              ? savedName
                              : caregiver.split('@').first;
                          CallService.instance.startCall(callLabel);
                          Navigator.push(context, MaterialPageRoute(builder: (_) => const CallScreen()));
                        },
                        icon: const Icon(Icons.call, size: 20, color: Colors.white),
                        label: const Text(
                          'Call Caregiver',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.periwinkle,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          elevation: 0,
                        ),
                      ),
                    ),
                    if (activeRequest != null) ...[
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        height: 48,
                        child: OutlinedButton(
                          onPressed: () {
                            if (requests.isNotEmpty) {
                              final updatedRequests = List<PatientRequestModel>.from(globalActiveRequests.value);
                              final cancelled = updatedRequests.removeLast();
                              globalActiveRequests.value = updatedRequests;
                              SyncService.instance.cancelRequest(cancelled.id);
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Request Cancelled.'),
                                  backgroundColor: AppColors.error,
                                ),
                              );
                            }
                          },
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(color: Colors.grey.shade300, width: 1.5),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: const Text(
                            'Cancel Request',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                              color: AppColors.textDeep,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCard({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade200),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.02),
            blurRadius: 10,
            offset: const Offset(0, 4),
          )
        ],
      ),
      child: child,
    );
  }

  Widget _buildTimelineItem(
    IconData icon,
    String title,
    String subtitle, {
    bool isActive = false,
    bool hasLine = true,
    bool isSmallIcon = false,
    bool isGreyText = false,
  }) {
    Color iconColor = isActive
        ? AppColors.periwinkle
        : (isGreyText ? Colors.grey.shade300 : AppColors.textSecondary);
    Color textColor = isGreyText
        ? Colors.grey.shade400
        : AppColors.navy;
    Color subtitleColor = isGreyText
        ? Colors.grey.shade300
        : AppColors.textSecondary;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Column(
            children: [
              Icon(icon, color: iconColor, size: isSmallIcon ? 14 : 24),
              if (hasLine)
                Expanded(
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    width: 2,
                    color: Colors.grey.shade200,
                  ),
                ),
            ],
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: hasLine ? 24.0 : 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                      color: textColor,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: subtitleColor,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// HISTORY SCREEN
// -------------------------------------------------------------
class HistoryScreen extends StatelessWidget {
  const HistoryScreen({super.key});

  String _formatDate(DateTime date) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    int hour = date.hour;
    String minute = date.minute.toString().padLeft(2, '0');
    String ampm = hour >= 12 ? 'PM' : 'AM';
    hour = hour % 12 == 0 ? 12 : hour % 12;
    return '${months[date.month - 1]} ${date.day} • $hour:$minute $ampm';
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20.0),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: const [
              Text(
                'History',
                style: TextStyle(color: AppColors.navy, fontSize: 22, fontWeight: FontWeight.bold),
              ),
            ],
          ),
          const SizedBox(height: 20),
          ValueListenableBuilder<List<HistoryLogModel>>(
            valueListenable: globalHistoryLogs,
            builder: (context, logs, child) {
              if (logs.isEmpty) {
                return const Center(
                  child: Padding(
                    padding: EdgeInsets.all(40.0),
                    child: Text('No history available yet.', style: TextStyle(color: AppColors.textSecondary)),
                  ),
                );
              }
              return Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.grey.shade200),
                ),
                child: ListView.separated(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: logs.length,
                  separatorBuilder: (context, index) => Divider(height: 1, thickness: 1, color: Colors.grey.shade100),
                  itemBuilder: (context, index) {
                    final log = logs[index];
                    return _buildHistoryItem(
                      icon: log.icon,
                      title: log.title,
                      subtitle: '${log.subtitle} • ${_formatDate(log.timestamp)}',
                      status: log.statusText,
                      audioPath: log.audioPath,
                    );
                  },
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryItem({required IconData icon, required String title, required String subtitle, required String status, String? audioPath}) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 20.0),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: const BoxDecoration(color: AppColors.softPeriwinkle, shape: BoxShape.circle),
            child: Icon(icon, color: AppColors.periwinkle, size: 24),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: AppColors.navy)),
                const SizedBox(height: 4),
                Text(subtitle, style: const TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                if (audioPath != null) ...[
                  const SizedBox(height: 8),
                  GestureDetector(
                    onTap: () {
                      final player = AudioPlayer();
                      player.play(audioSourceFor(audioPath));
                    },
                    child: const Row(
                      children: [
                        Icon(Icons.play_circle_fill, color: AppColors.periwinkle, size: 20),
                        SizedBox(width: 4),
                        Text('Play Audio', style: TextStyle(color: AppColors.periwinkle, fontSize: 12, fontWeight: FontWeight.bold))
                      ],
                    ),
                  )
                ]
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(color: AppColors.softPeriwinkle, borderRadius: BorderRadius.circular(20)),
            child: Text(
              status,
              style: const TextStyle(color: AppColors.periwinkle, fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// PROFILE SCREEN (WITH DYNAMIC AVATAR UPLOAD)
// -------------------------------------------------------------
// -------------------------------------------------------------
// PATIENT <-> CAREGIVER LINKING (QR code)
// -------------------------------------------------------------

// Patient side: shows a 6-digit code as a QR (and as plain text) that a
// caregiver scans to link the two accounts. Regenerates every 10 minutes.
class PatientLinkQrScreen extends StatefulWidget {
  const PatientLinkQrScreen({super.key});

  @override
  State<PatientLinkQrScreen> createState() => _PatientLinkQrScreenState();
}

class _PatientLinkQrScreenState extends State<PatientLinkQrScreen> {
  String? _code;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadCode();
  }

  Future<void> _loadCode() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final result = await SyncService.instance.requestLinkCode();
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (result != null && result['status'] == 'success') {
        _code = result['code'] as String;
      } else {
        _error = result?['message'] as String? ?? 'Could not generate a code. Check your connection.';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.softGray,
      appBar: AppBar(
        title: const Text('Link a Caregiver'),
        backgroundColor: Colors.white,
        foregroundColor: AppColors.navy,
        elevation: 0,
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Text(
                'Ask your caregiver to open their app and scan this code',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, color: AppColors.textDeep, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 28),
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 20, offset: const Offset(0, 8))],
                ),
                child: SizedBox(
                  width: 220,
                  height: 220,
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _error != null
                          ? Center(
                              child: Icon(Icons.error_outline, color: AppColors.error, size: 48),
                            )
                          : QrImageView(
                              data: 'ALALAY_LINK:$_code',
                              size: 220,
                              backgroundColor: Colors.white,
                            ),
                ),
              ),
              const SizedBox(height: 20),
              if (_error != null)
                Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.error))
              else if (_code != null) ...[
                const Text('Or enter this code manually:', style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                const SizedBox(height: 6),
                Text(
                  _code!,
                  style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800, color: AppColors.periwinkle, letterSpacing: 4),
                ),
                const SizedBox(height: 4),
                const Text('Expires in 10 minutes', style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
              ],
              const SizedBox(height: 24),
              TextButton.icon(
                onPressed: _loading ? null : _loadCode,
                icon: const Icon(Icons.refresh),
                label: const Text('Generate New Code'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// Caregiver side: scans the patient's QR code to link the two accounts.
class CaregiverLinkScannerScreen extends StatefulWidget {
  const CaregiverLinkScannerScreen({super.key});

  @override
  State<CaregiverLinkScannerScreen> createState() => _CaregiverLinkScannerScreenState();
}

class _CaregiverLinkScannerScreenState extends State<CaregiverLinkScannerScreen> {
  bool _handled = false;
  bool _submitting = false;
  String? _error;

  Future<void> _handleCode(String rawCode) async {
    if (_handled || _submitting) return;
    String code = rawCode.trim();
    if (code.startsWith('ALALAY_LINK:')) {
      code = code.substring('ALALAY_LINK:'.length);
    }
    if (code.length < 4) return;
    setState(() {
      _handled = true;
      _submitting = true;
      _error = null;
    });

    final result = await SyncService.instance.linkByCode(code);
    if (!mounted) return;

    if (result != null && result['status'] == 'success') {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _submitting = false;
        _handled = false;
        _error = result?['message'] as String? ?? 'Could not link. Try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Scan Patient QR Code'),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      body: Stack(
        children: [
          MobileScanner(
            onDetect: (capture) {
              for (final barcode in capture.barcodes) {
                final value = barcode.rawValue;
                if (value != null) {
                  _handleCode(value);
                  break;
                }
              }
            },
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 40,
            child: Column(
              children: [
                if (_submitting)
                  const CircularProgressIndicator(color: Colors.white)
                else if (_error != null)
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 24),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: AppColors.error, borderRadius: BorderRadius.circular(12)),
                    child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                  )
                else
                  const Text('Point the camera at the patient\'s QR code', style: TextStyle(color: Colors.white70)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// Small "Linked Account" card shown inside the Profile screen for both roles.
class LinkedAccountCard extends StatelessWidget {
  const LinkedAccountCard({super.key});

  @override
  Widget build(BuildContext context) {
    final isCaregiver = globalCurrentUser.value?.roleIndex == 0;

    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 10, offset: const Offset(0, 4))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.qr_code_2, color: AppColors.periwinkle),
              const SizedBox(width: 8),
              Text(
                isCaregiver ? 'Linked Patient' : 'Linked Caregiver',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.navy),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ListenableBuilder(
            listenable: Listenable.merge([globalLinkedPeerEmail, globalLinkedCaregivers]),
            builder: (context, _) {
              final peerEmail = globalLinkedPeerEmail.value;
              final linked = peerEmail != null && peerEmail.isNotEmpty;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (linked)
                    Row(
                      children: [
                        const Icon(Icons.check_circle, color: AppColors.success, size: 18),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            (!isCaregiver && globalLinkedCaregivers.value.length > 1) ? globalLinkedCaregivers.value.join(', ') : peerEmail,
                            style: const TextStyle(color: AppColors.textDeep, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    )
                  else
                    Text(
                      isCaregiver
                          ? 'Not linked to a patient yet. Scan their QR code to start receiving requests.'
                          : 'No caregiver linked yet. Show your QR code to your caregiver.',
                      style: const TextStyle(color: AppColors.textSecondary, fontSize: 13),
                    ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: () async {
                            if (isCaregiver) {
                              final result = await Navigator.push(
                                context,
                                MaterialPageRoute(builder: (_) => const CaregiverLinkScannerScreen()),
                              );
                              if (result == true && context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Linked successfully!'), backgroundColor: AppColors.success),
                                );
                              }
                            } else {
                              Navigator.push(context, MaterialPageRoute(builder: (_) => const PatientLinkQrScreen()));
                            }
                          },
                          icon: Icon(isCaregiver ? Icons.qr_code_scanner : Icons.qr_code, size: 18),
                          label: Text(isCaregiver ? 'Scan QR Code' : 'Show My QR Code'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.periwinkle,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                        ),
                      ),
                      if (linked) ...[
                        const SizedBox(width: 10),
                        OutlinedButton(
                          onPressed: () async {
                            final confirm = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: const Text('Unlink Account?'),
                                content: Text('This will disconnect you from $peerEmail.'),
                                actions: [
                                  TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                                  TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Unlink')),
                                ],
                              ),
                            );
                            if (confirm == true) {
                              await SyncService.instance.unlinkPeer();
                            }
                          },
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.error,
                            side: const BorderSide(color: AppColors.error),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          child: const Text('Unlink'),
                        ),
                      ],
                    ],
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// DISPENSER PAIRING (caregiver scans the QR code stuck on the ESP32)
// -------------------------------------------------------------
// The dispenser is shared: no dispenser QR is scanned. It connects by itself the first time a caregiver
// scans the patient's QR code while a dispenser is switched on, and every caregiver of the patient can use it.
class DispenserCard extends StatelessWidget {
  const DispenserCard({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 10, offset: const Offset(0, 4))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.medication_liquid, color: AppColors.turquoise),
              const SizedBox(width: 8),
              Expanded(
                child: ValueListenableBuilder<String?>(
                  valueListenable: globalSelectedPatient,
                  builder: (context, _, __) => Text(
                    'Dispenser for ${selectedPatientLabel()}',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.navy),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ValueListenableBuilder<Map<String, dynamic>?>(
            valueListenable: globalDeviceInfo,
            builder: (context, dev, _) {
              if (dev == null) {
                return const Text(
                  'No dispenser connected yet. Scan the QR code on the dispenser (Home > Scan Dispenser QR) when a medicine is due and it connects automatically.',
                  style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
                );
              }
              final online = dev['online'] == true;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.circle, size: 12, color: online ? AppColors.success : AppColors.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${dev['id']} - ${online ? 'Online' : 'Offline'}',
                          style: const TextStyle(color: AppColors.textDeep, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Every caregiver linked to this patient can use it. Scheduled doses are released only after scanning its QR code, inside the one-hour window.',
                    style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// CAREGIVER: SWITCH BETWEEN PATIENTS
// -------------------------------------------------------------
class PatientSelectorBar extends StatelessWidget {
  const PatientSelectorBar({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([globalLinkedPatients, globalSelectedPatient, globalPatientAlerts]),
      builder: (context, _) {
        final patients = globalLinkedPatients.value;
        if (patients.length < 2) return const SizedBox.shrink();
        final selected = globalSelectedPatient.value;
        final alerts = globalPatientAlerts.value;
        return Container(
          width: double.infinity,
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: patients.map((p) {
                final isSelected = p.email == selected;
                final needsAttention = alerts.contains(p.email);
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    selected: isSelected,
                    showCheckmark: false,
                    onSelected: (_) => SyncService.instance.selectPatient(p.email),
                    selectedColor: AppColors.softPeriwinkle,
                    backgroundColor: AppColors.softGray,
                    side: BorderSide(color: isSelected ? AppColors.periwinkle : Colors.grey.shade300),
                    avatar: needsAttention ? const Icon(Icons.circle, size: 10, color: AppColors.error) : null,
                    label: Text(
                      p.label,
                      style: TextStyle(
                        color: isSelected ? AppColors.periwinkle : AppColors.textDeep,
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        );
      },
    );
  }
}

// Profile card for the caregiver: every linked patient, pick one, link more, or unlink.
class LinkedPatientsCard extends StatelessWidget {
  const LinkedPatientsCard({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 10, offset: const Offset(0, 4))],
      ),
      child: ListenableBuilder(
        listenable: Listenable.merge([globalLinkedPatients, globalSelectedPatient]),
        builder: (context, _) {
          final patients = globalLinkedPatients.value;
          final selected = globalSelectedPatient.value;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.groups, color: AppColors.periwinkle),
                  const SizedBox(width: 8),
                  Text(
                    'My Patients (${patients.length})',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.navy),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (patients.isEmpty)
                const Text(
                  'No patients yet. Scan a patient QR code to start caring for them.',
                  style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
                )
              else
                ...patients.map((p) {
                  final isSelected = p.email == selected;
                  return Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: isSelected ? AppColors.softPeriwinkle : AppColors.softGray,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: isSelected ? AppColors.periwinkle : Colors.grey.shade200),
                    ),
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 16,
                          backgroundColor: AppColors.periwinkle,
                          child: Text(
                            p.label.isEmpty ? '?' : p.label[0].toUpperCase(),
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(p.label, style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.navy)),
                              Text(p.email, style: const TextStyle(fontSize: 11, color: AppColors.textSecondary), overflow: TextOverflow.ellipsis),
                            ],
                          ),
                        ),
                        if (isSelected)
                          const Text('Selected', style: TextStyle(color: AppColors.periwinkle, fontSize: 12, fontWeight: FontWeight.bold))
                        else
                          TextButton(
                            onPressed: () => SyncService.instance.selectPatient(p.email),
                            child: const Text('Select'),
                          ),
                        IconButton(
                          tooltip: 'Unlink',
                          icon: const Icon(Icons.link_off, color: AppColors.error, size: 20),
                          onPressed: () async {
                            final confirm = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: Text('Unlink ${p.label}?'),
                                content: const Text('You will stop receiving their requests and medicine alarms. Their dispenser stays paired to them.'),
                                actions: [
                                  TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                                  TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Unlink')),
                                ],
                              ),
                            );
                            if (confirm == true) {
                              await SyncService.instance.unlinkPatient(p.email);
                            }
                          },
                        ),
                      ],
                    ),
                  );
                }),
              const SizedBox(height: 6),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: () async {
                    final result = await Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const CaregiverLinkScannerScreen()),
                    );
                    if (result == true && context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Patient linked!'), backgroundColor: AppColors.success),
                      );
                    }
                  },
                  icon: const Icon(Icons.qr_code_scanner, size: 18),
                  label: Text(patients.isEmpty ? 'Scan Patient QR Code' : 'Link Another Patient'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.periwinkle,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  late TextEditingController _nameController;
  late TextEditingController _ageController;
  late TextEditingController _medicalConditionController;
  late TextEditingController _emergencyContactController;
  late TextEditingController _addressController;
  String? _selectedGender;

  @override
  void initState() {
    super.initState();
    final user = globalCurrentUser.value;
    _nameController = TextEditingController(text: user?.name ?? '');
    _ageController = TextEditingController(text: user?.age ?? '');
    _selectedGender = _genders.contains(user?.gender) ? user!.gender : null;
    _medicalConditionController = TextEditingController(text: user?.medicalCondition ?? '');
    _emergencyContactController = TextEditingController(text: user?.emergencyContact ?? '');
    _addressController = TextEditingController(text: user?.address ?? '');
    // The saved details arrive a moment after sign-in, so refresh the fields when they do.
    globalCurrentUser.addListener(_onUserChanged);
  }

  static const List<String> _genders = ['Male', 'Female', 'Others'];
  bool _saving = false;

  void _onUserChanged() {
    final user = globalCurrentUser.value;
    if (user == null || !mounted) return;
    void fill(TextEditingController c, String v) {
      if (c.text != v) c.text = v;
    }

    fill(_nameController, user.name);
    fill(_ageController, user.age);
    fill(_medicalConditionController, user.medicalCondition);
    fill(_emergencyContactController, user.emergencyContact);
    fill(_addressController, user.address);
    setState(() => _selectedGender = _genders.contains(user.gender) ? user.gender : null);
  }

  Future<void> _saveProfile() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter your name.'), behavior: SnackBarBehavior.floating),
      );
      return;
    }
    setState(() => _saving = true);
    final ok = await SyncService.instance.saveProfile(
      name: name,
      age: _ageController.text.trim(),
      gender: _selectedGender ?? '',
      medicalCondition: _medicalConditionController.text.trim(),
      emergencyContact: _emergencyContactController.text.trim(),
      address: _addressController.text.trim(),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? 'Profile saved!' : 'Could not save. Check your connection and try again.'),
        backgroundColor: ok ? AppColors.success : AppColors.error,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  void dispose() {
    globalCurrentUser.removeListener(_onUserChanged);
    _nameController.dispose();
    _ageController.dispose();
    _medicalConditionController.dispose();
    _emergencyContactController.dispose();
    _addressController.dispose();
    super.dispose();
  }

  Future<void> _pickImage(ValueNotifier<String?> targetNotifier) async {
    final ImagePicker picker = ImagePicker();
    // Shrunk so it is small enough to save and to load quickly on the other phone.
    final XFile? image = await picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 512,
      maxHeight: 512,
      imageQuality: 75,
    );
    if (image == null) return;
    final base64Image = base64Encode(await image.readAsBytes());
    final previous = targetNotifier.value;
    targetNotifier.value = base64Image; // show it straight away
    final saved = await SyncService.instance.saveAvatar(base64Image);
    if (!saved) targetNotifier.value = previous; // not saved, so don't pretend it was
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(saved ? 'Profile picture saved!' : 'Could not save the picture. Check your connection and try again.'),
        backgroundColor: saved ? AppColors.success : AppColors.error,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = globalCurrentUser.value;
    final isCaregiver = user?.roleIndex == 0;
    final targetNotifier = isCaregiver ? globalCaregiverAvatar : globalPatientAvatar;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20.0),
      child: Column(
        children: [
          if (globalCurrentUser.value?.roleIndex == 0) ...[
            const LinkedPatientsCard(),
            const DispenserCard(),
          ] else
            const LinkedAccountCard(),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.grey.shade200),
            ),
            child: Row(
              children: [
                ValueListenableBuilder<String?>(
                  valueListenable: targetNotifier,
                  builder: (context, base64Image, child) {
                    return Stack(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(color: AppColors.periwinkle, width: 2),
                          ),
                          child: CustomProfileAvatar(
                            base64Image: base64Image,
                            radius: 34,
                            iconSize: 42,
                          ),
                        ),
                        Positioned(
                          bottom: 0,
                          right: 0,
                          child: GestureDetector(
                            onTap: () => _pickImage(targetNotifier),
                            child: const CircleAvatar(
                              radius: 12,
                              backgroundColor: AppColors.periwinkle,
                              child: Icon(Icons.camera_alt, size: 13, color: Colors.white),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(width: 16),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _nameController.text,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                        color: AppColors.navy,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      isCaregiver ? 'Caregiver Account' : 'Patient Account',
                      style: const TextStyle(
                        fontSize: 13,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.grey.shade200),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Profile Information',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: AppColors.navy,
                  ),
                ),
                const SizedBox(height: 20),
                _buildTextField('Name', _nameController),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(child: _buildTextField('Age', _ageController)),
                    const SizedBox(width: 16),
                    Expanded(child: _buildDropdownGenderField()),
                  ],
                ),
                const SizedBox(height: 16),
                if (!isCaregiver) ...[
                  _buildTextField('Medical Condition', _medicalConditionController),
                  const SizedBox(height: 16),
                ],
                _buildTextField('Emergency Contact', _emergencyContactController),
                const SizedBox(height: 16),
                _buildTextField(
                  'Address',
                  _addressController,
                  maxLines: 2,
                ),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    onPressed: _saving ? null : _saveProfile,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.periwinkle,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      elevation: 0,
                    ),
                    child: _saving
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                          )
                        : const Text(
                            'Save Changes',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: TextButton.icon(
              onPressed: () {
                SyncService.instance.stop();
                globalCurrentUser.value = null;
                Navigator.pushAndRemoveUntil(
                  context,
                  MaterialPageRoute(
                    builder: (context) => const ChooseRoleScreen(),
                  ),
                  (route) => false,
                );
              },
              icon: const Icon(Icons.logout, color: AppColors.error, size: 20),
              label: const Text(
                'Logout',
                style: TextStyle(
                  color: AppColors.error,
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                ),
              ),
              style: TextButton.styleFrom(
                backgroundColor: AppColors.errorSoft,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: const BorderSide(color: AppColors.errorBorder),
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _buildDropdownGenderField() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Gender',
          style: TextStyle(
            color: AppColors.textSecondary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<String>(
          key: ValueKey(_selectedGender), // rebuild when the saved value is loaded
          initialValue: _selectedGender,
          items: const [
            DropdownMenuItem(value: 'Male', child: Text('Male')),
            DropdownMenuItem(value: 'Female', child: Text('Female')),
            DropdownMenuItem(value: 'Others', child: Text('Others')),
          ],
          onChanged: (val) {
            if (val != null) {
              setState(() {
                _selectedGender = val;
              });
            }
          },
          style: const TextStyle(fontSize: 15, color: AppColors.navy),
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: AppColors.softGray,
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade200),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade200),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: AppColors.periwinkle),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTextField(
    String label,
    TextEditingController controller, {
    int maxLines = 1,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: controller,
          maxLines: maxLines,
          style: const TextStyle(fontSize: 15, color: AppColors.navy),
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: AppColors.softGray,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 16,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade200),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade200),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: AppColors.periwinkle),
            ),
          ),
        ),
      ],
    );
  }
}

// -------------------------------------------------------------
// CAREGIVER DASHBOARD SCREEN
// -------------------------------------------------------------
// -------------------------------------------------------------
// CAREGIVER MEDICATION ALARM CARD (alerts the caregiver when a dose is due)
// -------------------------------------------------------------
class CaregiverMedicationAlarmCard extends StatefulWidget {
  final MedicationTimerModel medication;

  const CaregiverMedicationAlarmCard({super.key, required this.medication});

  @override
  State<CaregiverMedicationAlarmCard> createState() => _CaregiverMedicationAlarmCardState();
}

class _CaregiverMedicationAlarmCardState extends State<CaregiverMedicationAlarmCard> {
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  @override
  void initState() {
    super.initState();
    _updateRemainingTime();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) => _updateRemainingTime());
  }

  void _updateRemainingTime() {
    final difference = widget.medication.targetTime.difference(DateTime.now());
    final next = difference.isNegative ? Duration.zero : difference;
    if (!mounted) return;
    if (next != _remaining) setState(() => _remaining = next);
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  String _formatTimeOfDay(DateTime time) {
    int hour = time.hour;
    String minute = time.minute.toString().padLeft(2, '0');
    String ampm = hour >= 12 ? 'PM' : 'AM';
    hour = hour % 12;
    if (hour == 0) hour = 12;
    return '$hour:$minute $ampm';
  }

  Widget _statusStrip() {
    final med = widget.medication;
    final comp = med.compartment;
    final until = med.windowEnd != null ? ' before ${_formatTimeOfDay(med.windowEnd!)}' : '';
    Color color;
    IconData icon;
    String text;
    var spinner = false;

    switch (med.status) {
      case 'completed':
        color = AppColors.success;
        icon = Icons.check_circle;
        text = 'Completed: dispensed from Compartment $comp. Tap the check once the patient has taken it.';
        break;
      case 'dispensing':
        color = AppColors.periwinkle;
        icon = Icons.settings_remote;
        text = 'Dispensing from Compartment $comp...';
        spinner = true;
        break;
      case 'due':
        color = AppColors.error;
        icon = Icons.qr_code_scanner;
        text = 'DUE NOW: scan the dispenser QR code$until to dispense. After that it is marked Missed.';
        break;
      default:
        color = AppColors.periwinkle;
        icon = Icons.qr_code_scanner;
        text = 'At this time, scan the dispenser QR code to dispense from Compartment $comp.';
    }

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withValues(alpha: 0.4)),
        ),
        child: Row(
          children: [
            if (spinner)
              SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: color))
            else
              Icon(icon, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final med = widget.medication;
    final minutes = _remaining.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = _remaining.inSeconds.remainder(60).toString().padLeft(2, '0');
    final hours = _remaining.inHours.toString().padLeft(2, '0');
    final isDue = med.status == 'due';

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isDue ? AppColors.errorSoft : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: isDue ? AppColors.error : Colors.grey.shade200, width: isDue ? 2 : 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.medication, color: isDue ? AppColors.error : AppColors.periwinkle),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(med.medicineName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                    Text(
                      '${_formatTimeOfDay(med.targetTime)} • ${med.dosage}${med.compartment != null ? ' • Compartment ${med.compartment}' : ''}',
                      style: const TextStyle(color: AppColors.textSecondary, fontSize: 13),
                    ),
                  ],
                ),
              ),
              if (med.status == 'completed')
                IconButton(
                  tooltip: 'Patient has taken it',
                  icon: const Icon(Icons.check_circle_outline, color: AppColors.success),
                  onPressed: () {
                    markMedicationAsTakenGlobal(med.id);
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('${med.medicineName} confirmed as taken.'), backgroundColor: AppColors.success),
                    );
                  },
                ),
              IconButton(
                icon: const Icon(Icons.delete_outline, color: AppColors.error),
                onPressed: () {
                  final list = List<MedicationTimerModel>.from(globalActiveMedications.value);
                  list.removeWhere((i) => i.id == med.id);
                  globalActiveMedications.value = list;
                  SyncService.instance.deleteMedication(med.id);
                },
              ),
            ],
          ),
          _statusStrip(),
          if (med.status == 'upcoming') ...[
            const SizedBox(height: 6),
            Text(
              'Time remaining: $hours:$minutes:$seconds',
              style: const TextStyle(color: AppColors.periwinkle, fontWeight: FontWeight.w600, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// SCAN THE PATIENT QR TO DISPENSE A SCHEDULED DOSE
// -------------------------------------------------------------
class DispenseScanScreen extends StatefulWidget {
  const DispenseScanScreen({super.key});

  @override
  State<DispenseScanScreen> createState() => _DispenseScanScreenState();
}

class _DispenseScanScreenState extends State<DispenseScanScreen> {
  bool _busy = false;
  String? _error;
  DateTime? _pauseUntil;

  Future<void> _handle(String raw) async {
    if (_busy) return;
    if (_pauseUntil != null && DateTime.now().isBefore(_pauseUntil!)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await SyncService.instance.scanDispenser(raw.trim());
    if (!mounted) return;
    if (result != null && result['status'] == 'success') {
      Navigator.pop(context, result);
      return;
    }
    var message = (result?['message'] ?? 'Could not process the QR code.').toString();
    if (result?['next_time'] != null) {
      final t = DateTime.parse(result!['next_time'] as String).toLocal();
      final hour = t.hour % 12 == 0 ? 12 : t.hour % 12;
      message += ' Next schedule: $hour:${t.minute.toString().padLeft(2, '0')} ${t.hour >= 12 ? 'PM' : 'AM'}.';
    }
    _pauseUntil = DateTime.now().add(const Duration(seconds: 3));
    setState(() {
      _busy = false;
      _error = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Scan Dispenser QR'),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      body: Stack(
        children: [
          MobileScanner(
            onDetect: (capture) {
              for (final barcode in capture.barcodes) {
                final value = barcode.rawValue;
                if (value == null) continue;
                // The dispenser sticker holds its ID (e.g. ALALAY-ESP32-001); other app QR codes contain a ':' prefix.
                if (!value.contains(':') || value.startsWith('ALALAY_DEVICE:')) {
                  _handle(value);
                } else if (_error == null && !_busy) {
                  setState(() => _error = 'That is not the dispenser QR code. Scan the "SCAN TO OPERATE" code on the dispenser.');
                }
                break;
              }
            },
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 40,
            child: Column(
              children: [
                if (_busy)
                  const CircularProgressIndicator(color: Colors.white)
                else if (_error != null)
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 24),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: AppColors.error, borderRadius: BorderRadius.circular(12)),
                    child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                  )
                else
                  const Text('Point the camera at the "SCAN TO OPERATE" QR code on the dispenser', style: TextStyle(color: Colors.white70)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// Shows each medication being released and whether the dispenser confirmed it.
class DispenseProgressDialog extends StatefulWidget {
  final Map<String, dynamic> result;
  const DispenseProgressDialog({super.key, required this.result});

  @override
  State<DispenseProgressDialog> createState() => _DispenseProgressDialogState();
}

class _DispenseProgressDialogState extends State<DispenseProgressDialog> {
  late final List<Map<String, dynamic>> _meds;
  final Map<String, String> _state = {};
  Timer? _timer;
  int _ticks = 0;

  bool get _finished => _state.values.every((v) => v != 'dispensing');

  @override
  void initState() {
    super.initState();
    _meds = ((widget.result['medications'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
    for (final m in _meds) {
      _state[m['id'] as String] = 'dispensing';
    }
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  Future<void> _poll() async {
    _ticks++;
    final items = await SyncService.instance.scheduleStatus(_meds.map((m) => m['id'] as String).toList());
    if (!mounted) return;
    setState(() {
      for (final it in items) {
        _state[it['id'] as String] = it['state'] as String;
      }
      if (_ticks >= 35) {
        for (final k in _state.keys.toList()) {
          if (_state[k] == 'dispensing') _state[k] = 'uncertain';
        }
      }
    });
    if (_finished) _timer?.cancel();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Widget _row(Map<String, dynamic> m) {
    final st = _state[m['id']] ?? 'dispensing';
    Widget leading;
    String text;
    Color color;
    switch (st) {
      case 'completed':
        leading = const Icon(Icons.check_circle, color: AppColors.success);
        text = 'Dispensed';
        color = AppColors.success;
        break;
      case 'failed':
        leading = const Icon(Icons.error_outline, color: AppColors.error);
        text = 'The dispenser did not receive it. The dose is still available: scan again.';
        color = AppColors.error;
        break;
      case 'uncertain':
        leading = const Icon(Icons.help_outline, color: AppColors.warning);
        text = 'No confirmation from the dispenser. Check the compartment.';
        color = AppColors.warning;
        break;
      default:
        leading = const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5));
        text = 'Dispensing...';
        color = AppColors.periwinkle;
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          leading,
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${m['name']} (${m['dosage']}) • Compartment ${m['compartment']}', style: const TextStyle(fontWeight: FontWeight.bold)),
                Text(text, style: TextStyle(color: color, fontSize: 12)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Dispensing for ${widget.result['patient_name']}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final m in _meds) _row(m),
          if (widget.result['more_due'] == true) ...[
            const SizedBox(height: 10),
            const Text('Another schedule is also due. Scan the QR code again to dispense it.',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: _finished ? () => Navigator.pop(context) : null, child: const Text('Done')),
      ],
    );
  }
}

// -------------------------------------------------------------
// PATIENT: MY MEDICINE QR (shown to the caregiver at medicine time)
// -------------------------------------------------------------
class PatientMedicineQrScreen extends StatefulWidget {
  const PatientMedicineQrScreen({super.key});

  @override
  State<PatientMedicineQrScreen> createState() => _PatientMedicineQrScreenState();
}

class _PatientMedicineQrScreenState extends State<PatientMedicineQrScreen> {
  String? _token;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final t = await SyncService.instance.getPatientQr();
    if (!mounted) return;
    setState(() {
      _token = t;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.softGray,
      appBar: AppBar(
        title: const Text('My Medicine QR'),
        backgroundColor: Colors.white,
        foregroundColor: AppColors.navy,
        elevation: 0,
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Text(
                'Show this to your caregiver at medicine time. They scan it to dispense your scheduled medicine.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, color: AppColors.textDeep, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 28),
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 20, offset: const Offset(0, 8))],
                ),
                child: SizedBox(
                  width: 240,
                  height: 240,
                  child: _loading
                      ? const Center(child: CircularProgressIndicator())
                      : _token == null
                          ? const Center(child: Icon(Icons.error_outline, color: AppColors.error, size: 48))
                          : QrImageView(data: 'ALALAY_PATIENT:$_token', size: 240, backgroundColor: Colors.white),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                _token == null && !_loading
                    ? 'Could not load your QR code. Check your connection.'
                    : 'This code stays the same. Only caregivers linked to you can use it.',
                textAlign: TextAlign.center,
                style: TextStyle(color: _token == null && !_loading ? AppColors.error : AppColors.textSecondary, fontSize: 13),
              ),
              if (_token == null && !_loading)
                TextButton.icon(onPressed: _load, icon: const Icon(Icons.refresh), label: const Text('Try again')),
            ],
          ),
        ),
      ),
    );
  }
}

class PatientMedicineQrCard extends StatelessWidget {
  const PatientMedicineQrCard({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 20),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 10, offset: const Offset(0, 4))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.qr_code_2, color: AppColors.turquoise),
              SizedBox(width: 8),
              Text('My Medicine QR', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.navy)),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            'At medicine time, your caregiver scans this code to dispense your scheduled medicine.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const PatientMedicineQrScreen())),
              icon: const Icon(Icons.qr_code, size: 18),
              label: const Text('Show My Medicine QR'),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.turquoise,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// Online / offline indicator for the dispenser of the patient on screen.
class DispenserStatusLine extends StatelessWidget {
  const DispenserStatusLine({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([globalDeviceInfo, globalSelectedPatient]),
      builder: (context, _) {
        final dev = globalDeviceInfo.value;
        final paired = dev != null;
        final online = dev?['online'] == true;
        final color = !paired ? AppColors.textSecondary : (online ? AppColors.success : AppColors.error);
        final label = !paired
            ? 'No dispenser connected yet. Scan its QR code to connect.'
            : 'Dispenser ${dev?['id']}: ${online ? 'Online' : 'Offline'}';
        return Row(
          children: [
            Icon(Icons.circle, size: 10, color: color),
            const SizedBox(width: 6),
            Flexible(child: Text(label, style: TextStyle(fontSize: 12, color: color, fontWeight: FontWeight.w600))),
          ],
        );
      },
    );
  }
}

// -------------------------------------------------------------
// MANUAL DISPENSER (bypasses the schedule): compartment 1 or 2, and how many tablets
// -------------------------------------------------------------
class ManualDispenserCard extends StatefulWidget {
  const ManualDispenserCard({super.key});

  @override
  State<ManualDispenserCard> createState() => _ManualDispenserCardState();
}

class _ManualDispenserCardState extends State<ManualDispenserCard> {
  int? _loadingServo; // 1 or 2 while a request is running
  int _tablets = 1;

  Future<void> _dispense(int servoId) async {
    final n = _tablets;
    final label = n == 1 ? '1 tablet' : '$n tablets';
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Dispense $label from Compartment $servoId?'),
        content: const Text('This releases medicine right now and bypasses the schedule.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.periwinkle, foregroundColor: Colors.white),
            child: const Text('Dispense'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;

    setState(() => _loadingServo = servoId);
    final result = await SyncService.instance.manualDispense(servoId, n);
    if (!mounted) return;
    setState(() => _loadingServo = null);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(result.ok ? 'Compartment $servoId: $label dispensed.' : result.message),
        backgroundColor: result.ok ? AppColors.success : (result.uncertain ? AppColors.warning : AppColors.error),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Widget _button(int servoId, IconData icon, Color color) {
    final isThisLoading = _loadingServo == servoId;
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: ElevatedButton.icon(
        onPressed: _loadingServo != null ? null : () => _dispense(servoId),
        icon: isThisLoading
            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5))
            : Icon(icon),
        label: Text(isThisLoading ? 'Dispensing...' : 'Dispense Compartment $servoId'),
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          disabledBackgroundColor: Colors.grey.shade300,
          disabledForegroundColor: AppColors.textSecondary,
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade200),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.medication_liquid, color: AppColors.turquoise),
              SizedBox(width: 8),
              Text('Manual Dispenser', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.navy)),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'Bypass the schedule and release tablets right now.',
            style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
          ),
          const SizedBox(height: 8),
          const DispenserStatusLine(),
          const SizedBox(height: 14),
          DropdownButtonFormField<int>(
            key: ValueKey('manual_tablets_$_tablets'),
            initialValue: _tablets,
            decoration: const InputDecoration(labelText: 'Number of tablets', border: OutlineInputBorder(), isDense: true),
            items: [
              for (var n = 1; n <= 5; n++) DropdownMenuItem<int>(value: n, child: Text(n == 1 ? '1 tablet' : '$n tablets')),
            ],
            onChanged: (v) => setState(() => _tablets = v ?? 1),
          ),
          const SizedBox(height: 12),
          _button(1, Icons.vaccines, AppColors.turquoise),
          const SizedBox(height: 10),
          _button(2, Icons.medication, AppColors.textSecondary),
        ],
      ),
    );
  }
}

class _ScheduleRow {
  final TextEditingController name = TextEditingController();
  int tablets = 1;
  int? compartment;
}

// Remembers which completed requests the caregiver has cleared from the dashboard.
// Kept outside the screen and saved to a small file, so it survives logout and app restarts.
class ClearedRequestStore {
  ClearedRequestStore._();
  static final ClearedRequestStore instance = ClearedRequestStore._();

  static const int _maxKept = 500; // keep the file small; oldest IDs are dropped first
  final Set<String> _ids = <String>{}; // insertion-ordered
  bool _loaded = false;

  Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/cleared_requests.json');
  }

  Future<void> load() async {
    if (_loaded) return;
    try {
      final f = await _file();
      if (await f.exists()) {
        final data = jsonDecode(await f.readAsString());
        if (data is List) {
          // saved IDs go first so they count as the oldest
          final current = _ids.toList();
          _ids
            ..clear()
            ..addAll(data.whereType<String>())
            ..addAll(current);
        }
      }
    } catch (e) {
      debugPrint('ClearedRequestStore load error: $e');
    }
    _loaded = true;
  }

  bool contains(String id) => _ids.contains(id);

  void add(Iterable<String> ids) {
    final before = _ids.length;
    _ids.addAll(ids);
    if (_ids.length == before) return;
    while (_ids.length > _maxKept) {
      _ids.remove(_ids.first);
    }
    _save();
  }

  Future<void> _save() async {
    if (!_loaded) await load(); // never overwrite the saved list before it has been read
    try {
      final f = await _file();
      await f.writeAsString(jsonEncode(_ids.toList()));
    } catch (e) {
      debugPrint('ClearedRequestStore save error: $e');
    }
  }
}

class CaregiverDashboardScreen extends StatefulWidget {
  const CaregiverDashboardScreen({super.key});

  @override
  State<CaregiverDashboardScreen> createState() => _CaregiverDashboardScreenState();
}

class _CaregiverDashboardScreenState extends State<CaregiverDashboardScreen> {
  // Completed requests the caregiver has cleared; saved so they stay hidden after logout/login.
  final ClearedRequestStore _cleared = ClearedRequestStore.instance;
  bool _seededCompleted = false;

  @override
  void initState() {
    super.initState();
    _cleared.load().then((_) {
      if (mounted) setState(() {});
    });
    _seedCompleted();
    markActiveRequestsAsReceivedByCaregiver();
    globalActiveRequests.addListener(_onRequestsChanged);
    globalActiveMedications.addListener(_onTimersChanged);
  }

  @override
  void dispose() {
    globalActiveRequests.removeListener(_onRequestsChanged);
    globalActiveMedications.removeListener(_onTimersChanged);
    super.dispose();
  }

  // Requests that are already completed when the dashboard first gets its data (for example right
  // after logging in) don't need to be shown again. Only done once, on the first non-empty list.
  void _seedCompleted() {
    if (_seededCompleted) return;
    final reqs = globalActiveRequests.value;
    if (reqs.isEmpty) return;
    _seededCompleted = true;
    _cleared.add(reqs.where((r) => r.isCompleted).map((r) => r.id));
  }

  void _onRequestsChanged() {
    if (mounted) {
      _seedCompleted();
      markActiveRequestsAsReceivedByCaregiver();
      setState(() {});
    }
  }

  void _onTimersChanged() {
    if (mounted) setState(() {});
  }

  // Called by the pull-down-from-the-top gesture (RefreshIndicator shows the spinner until this finishes).
  Future<void> _doRefresh() async {
    await Future.wait([
      SyncService.instance.refreshNow(),
      Future.delayed(const Duration(milliseconds: 600)), // keep the spinner visible long enough to notice
    ]);
    if (!mounted) return;
    // Pull-to-refresh clears out the requests that are already completed.
    setState(() {
      _cleared.add(
        globalActiveRequests.value.where((r) => r.isCompleted).map((r) => r.id),
      );
    });
  }

  void _acknowledgeRequest(PatientRequestModel request) {
    final currentRequests = List<PatientRequestModel>.from(globalActiveRequests.value);
    final index = currentRequests.indexWhere((req) => req.id == request.id);
    if (index != -1) {
      final now = DateTime.now();
      request.isAcknowledged = true;
      request.acknowledgedTimestamp = now;
      request.receivedTimestamp ??= now;

      globalActiveRequests.value = currentRequests;
      SyncService.instance.acknowledgeRequest(request);

      final newLog = HistoryLogModel(
        id: "${DateTime.now().millisecondsSinceEpoch}_ack",
        icon: request.icon,
        title: '${request.type} Acknowledged',
        subtitle: 'Patient: ${request.patientName}',
        timestamp: now,
        statusText: 'Acknowledged',
      );
      globalHistoryLogs.value = [newLog, ...globalHistoryLogs.value];
    }
  }

  void _markRequestArrived(PatientRequestModel request) {
    final currentRequests = List<PatientRequestModel>.from(globalActiveRequests.value);
    final index = currentRequests.indexWhere((req) => req.id == request.id);
    if (index != -1) {
      final now = DateTime.now();
      request.isCompleted = true;
      request.completedTimestamp = now;

      globalActiveRequests.value = currentRequests;
      SyncService.instance.completeRequest(request);

      final newLog = HistoryLogModel(
        id: "${DateTime.now().millisecondsSinceEpoch}_comp",
        icon: request.icon,
        title: '${request.type} Completed',
        subtitle: 'Caregiver Arrived for ${request.patientName}',
        timestamp: now,
        statusText: 'Completed',
      );
      globalHistoryLogs.value = [newLog, ...globalHistoryLogs.value];
    }
  }

  void _showSetMedicationDialog(BuildContext context) {
    final messenger = ScaffoldMessenger.of(context);
    final rows = <_ScheduleRow>[_ScheduleRow()];
    TimeOfDay? selectedTime;

    showDialog(
      context: context,
      builder: (dctx) {
        return StatefulBuilder(
          builder: (dctx, setState) {
            return AlertDialog(
              backgroundColor: Colors.white,
              scrollable: true,
              title: const Text('Set Schedule'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      border: Border.all(color: Colors.grey.shade400),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          selectedTime == null ? 'No time selected' : 'Time: ${selectedTime!.format(dctx)}',
                          style: TextStyle(fontSize: 16, color: selectedTime == null ? AppColors.textSecondary : AppColors.navy),
                        ),
                        ElevatedButton(
                          onPressed: () async {
                            final time = await showTimePicker(
                              context: dctx,
                              initialTime: TimeOfDay.now(),
                              builder: (ctx, child) => Theme(
                                data: Theme.of(ctx).copyWith(
                                  colorScheme: const ColorScheme.light(
                                    primary: AppColors.periwinkle,
                                    onPrimary: Colors.white,
                                    onSurface: Colors.black,
                                  ),
                                ),
                                child: child!,
                              ),
                            );
                            if (time != null) setState(() => selectedTime = time);
                          },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.softPeriwinkle,
                            foregroundColor: AppColors.periwinkle,
                            elevation: 0,
                          ),
                          child: const Text('Select Time'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  for (var i = 0; i < rows.length; i++) ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.softGray,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.grey.shade200),
                      ),
                      child: Column(
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text('Medication ${i + 1}', style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.navy)),
                              ),
                              if (rows.length > 1)
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.close, size: 18, color: AppColors.error),
                                  onPressed: () => setState(() => rows.removeAt(i)),
                                ),
                            ],
                          ),
                          TextField(
                            controller: rows[i].name,
                            decoration: const InputDecoration(labelText: 'Medicine name', hintText: 'e.g. Paracetamol', border: OutlineInputBorder()),
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<int>(
                            key: ValueKey('tab_${i}_${rows[i].tablets}'),
                            initialValue: rows[i].tablets,
                            decoration: const InputDecoration(labelText: 'Number of tablets', border: OutlineInputBorder()),
                            items: [
                              for (var n = 1; n <= 5; n++) DropdownMenuItem<int>(value: n, child: Text(n == 1 ? '1 tablet' : '$n tablets')),
                            ],
                            onChanged: (v) => setState(() => rows[i].tablets = v ?? 1),
                          ),
                          const SizedBox(height: 10),
                          DropdownButtonFormField<int>(
                            key: ValueKey('comp_${i}_${rows[i].compartment}'),
                            initialValue: rows[i].compartment,
                            hint: const Text('Select compartment'),
                            decoration: const InputDecoration(labelText: 'Dispense from', border: OutlineInputBorder()),
                            items: const [
                              DropdownMenuItem<int>(value: 1, child: Text('Compartment 1')),
                              DropdownMenuItem<int>(value: 2, child: Text('Compartment 2')),
                            ],
                            onChanged: (v) => setState(() => rows[i].compartment = v),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (rows.length < 2)
                    TextButton.icon(
                      onPressed: () => setState(() => rows.add(_ScheduleRow())),
                      icon: const Icon(Icons.add),
                      label: const Text('Add another medication'),
                    ),
                  const SizedBox(height: 6),
                  const Text(
                    'At this time you will be reminded to scan the QR code on the dispenser. The dose can be dispensed for 1 hour; after that it is marked Missed.',
                    style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                  ),
                ],
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(dctx), child: const Text('Cancel')),
                ElevatedButton(
                  onPressed: () async {
                    final used = <int>{};
                    String? problem;
                    if (selectedTime == null) problem = 'Please select a time.';
                    for (final r in rows) {
                      if (problem != null) break;
                      if (r.name.text.trim().isEmpty) {
                        problem = 'Every medication needs a name.';
                      } else if (r.compartment == null) {
                        problem = 'Choose a compartment for every medication.';
                      } else if (!used.add(r.compartment!)) {
                        problem = 'Two medications cannot use the same compartment.';
                      }
                    }
                    if (problem != null) {
                      messenger.showSnackBar(SnackBar(content: Text(problem), backgroundColor: AppColors.error));
                      return;
                    }
                    final now = DateTime.now();
                    var target = DateTime(now.year, now.month, now.day, selectedTime!.hour, selectedTime!.minute);
                    if (target.isBefore(now)) target = target.add(const Duration(days: 1));
                    final stamp = DateTime.now().millisecondsSinceEpoch;
                    final items = <Map<String, dynamic>>[
                      for (var i = 0; i < rows.length; i++)
                        {
                          'id': '${stamp}_$i',
                          'medicine_name': rows[i].name.text.trim(),
                          'tablets': rows[i].tablets,
                          'compartment': rows[i].compartment,
                        },
                    ];
                    final names = rows.map((r) => r.name.text.trim()).join(', ');
                    final timeText = selectedTime!.format(dctx);
                    final error = await SyncService.instance.addSchedule(target, items, '$names at $timeText');
                    if (!dctx.mounted) return;
                    if (error != null) {
                      messenger.showSnackBar(SnackBar(content: Text(error), backgroundColor: AppColors.error));
                      return;
                    }
                    Navigator.pop(dctx);
                    messenger.showSnackBar(SnackBar(content: Text('Schedule saved for $timeText.'), backgroundColor: AppColors.success));
                  },
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.periwinkle, foregroundColor: Colors.white),
                  child: const Text('Save Schedule'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      color: AppColors.periwinkle,
      backgroundColor: Colors.white,
      onRefresh: _doRefresh,
      child: SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.all(20.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ValueListenableBuilder<UserModel?>(
            valueListenable: globalCurrentUser,
            builder: (context, user, _) => LiveGreeting(
              name: user?.name ?? 'Mark',
              style: const TextStyle(
                color: AppColors.navy,
                fontSize: 26,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
              ),
            ),
          ),
          const SizedBox(height: 6),
          ListenableBuilder(
            listenable: Listenable.merge([globalSelectedPatient, globalLinkedPatients]),
            builder: (context, _) {
              final hasPatient = globalSelectedPatient.value != null;
              return Text(
                hasPatient
                    ? "Here is an overview of today's guided care for ${selectedPatientLabel()}."
                    : "Here is an overview of today's guided care.",
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 15,
                  fontWeight: FontWeight.w400,
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          const RealTimeHeader(),
          const SizedBox(height: 16),
          const OutOfPillsBanner(),
          ValueListenableBuilder<bool>(
            valueListenable: globalCaregiverLinked,
            builder: (context, linked, _) {
              if (linked) return const SizedBox.shrink();
              return Container(
                margin: const EdgeInsets.only(bottom: 16),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.warningSoft,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.warningBorder),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.link_off, color: AppColors.warning),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        "You're not linked to a patient yet. Go to Profile to scan their QR code.",
                        style: TextStyle(color: AppColors.textDeep, fontSize: 13, fontWeight: FontWeight.w500),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),

          const DispenserStatusLine(),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton.icon(
              onPressed: () async {
                final result = await Navigator.push<Map<String, dynamic>>(
                  context,
                  MaterialPageRoute(builder: (_) => const DispenseScanScreen()),
                );
                if (result != null && context.mounted) {
                  showDialog(context: context, barrierDismissible: false, builder: (_) => DispenseProgressDialog(result: result));
                }
              },
              icon: const Icon(Icons.qr_code_scanner, color: Colors.white),
              label: const Text(
                'Scan Dispenser QR to Dispense',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.turquoise,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                elevation: 0,
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton.icon(
              onPressed: () => _showSetMedicationDialog(context),
              icon: const Icon(Icons.add_alarm, color: Colors.white),
              label: const Text(
                'Set Schedule',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.periwinkle,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                elevation: 0,
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton.icon(
              onPressed: () {
                showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  builder: (context) => const VoiceRecordModal(),
                );
              },
              icon: const Icon(Icons.mic, color: Colors.white),
              label: const Text(
                'Record Voice Message',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.success,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                elevation: 0,
              ),
            ),
          ),
          const SizedBox(height: 32),

          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: const [
              Text(
                'High Priority Requests',
                style: TextStyle(
                  color: AppColors.navy,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Icon(Icons.notifications_active, size: 20, color: AppColors.periwinkle),
            ],
          ),
          const SizedBox(height: 16),

          ValueListenableBuilder<List<PatientRequestModel>>(
            valueListenable: globalActiveRequests,
            builder: (context, requests, child) {
              final patientRequests = requests
                  .where((req) => !req.isCaregiverSender && !_cleared.contains(req.id))
                  .toList();

              if (patientRequests.isEmpty) {
                return Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.grey.shade100),
                  ),
                  child: Column(
                    children: const [
                      Icon(Icons.check_circle_outline, size: 40, color: AppColors.textSecondary),
                      SizedBox(height: 12),
                      Text(
                        'All caught up!\nNo active patient requests.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: AppColors.textSecondary, fontSize: 14),
                      ),
                    ],
                  ),
                );
              }

              return Column(
                children: patientRequests.map((req) => _buildDynamicRequestCard(req)).toList(),
              );
            },
          ),
          const SizedBox(height: 20),

          const Text(
            'Scheduled Medications',
            style: TextStyle(
              color: AppColors.navy,
              fontSize: 16,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),

          ValueListenableBuilder<List<MedicationTimerModel>>(
            valueListenable: globalActiveMedications,
            builder: (context, meds, child) {
              if (meds.isEmpty) {
                return Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.grey.shade100),
                  ),
                  child: const Center(
                    child: Text(
                      'No schedules set yet. Tap Set Schedule to add one.',
                      style: TextStyle(color: AppColors.textSecondary, fontSize: 14),
                    ),
                  ),
                );
              }

              return Column(
                children: meds
                    .map((med) => CaregiverMedicationAlarmCard(key: ValueKey(med.id), medication: med))
                    .toList(),
              );
            },
          ),
          const SizedBox(height: 20),
          const ManualDispenserCard(),
        ],
      ),
    ),
    );
  }

  Widget _buildDynamicRequestCard(PatientRequestModel request) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: request.isCompleted
              ? AppColors.successBorder
              : (request.isAcknowledged ? AppColors.successBorder : AppColors.periwinkle),
          width: 2,
        ),
        boxShadow: [
          BoxShadow(
            color: AppColors.periwinkle.withValues(alpha: 0.05),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  ValueListenableBuilder<String?>(
                    valueListenable: globalPatientAvatar,
                    builder: (context, patientImage, child) {
                      return CustomProfileAvatar(
                        base64Image: patientImage,
                        radius: 20,
                        iconSize: 24,
                      );
                    },
                  ),
                  const SizedBox(width: 12),
                  Text(
                    request.patientName,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: AppColors.navy,
                    ),
                  ),
                ],
              ),
              Text(
                request.isCompleted
                    ? 'Completed'
                    : (request.isAcknowledged ? 'Accepted' : 'Pending'),
                style: TextStyle(
                  color: request.isCompleted
                      ? AppColors.success
                      : (request.isAcknowledged ? AppColors.success : AppColors.warning),
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: AppColors.softPeriwinkle,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(request.icon, color: AppColors.periwinkle, size: 24),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    '${request.type} needed',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.navy,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (request.audioPath != null) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () {
                  final player = AudioPlayer();
                  player.play(audioSourceFor(request.audioPath!));
                },
                icon: const Icon(Icons.play_arrow, color: Colors.white),
                label: const Text('Play Voice Message', style: TextStyle(color: Colors.white)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.periwinkle,
                ),
              ),
            )
          ],
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: request.isCompleted
                ? Container(
                    decoration: BoxDecoration(
                      color: AppColors.successSoft,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    alignment: Alignment.center,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: const [
                        Icon(Icons.check_circle, color: AppColors.success, size: 20),
                        SizedBox(width: 8),
                        Text(
                          'Completed',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                            color: AppColors.success,
                          ),
                        ),
                      ],
                    ),
                  )
                : request.isAcknowledged
                    ? ElevatedButton.icon(
                        onPressed: () => _markRequestArrived(request),
                        icon: const Icon(Icons.location_on, color: Colors.white, size: 20),
                        label: const Text(
                          'Arrived',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.success,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          elevation: 0,
                        ),
                      )
                    : ElevatedButton.icon(
                        onPressed: () => _acknowledgeRequest(request),
                        icon: const Icon(Icons.check_circle_outline, color: Colors.white, size: 20),
                        label: const Text(
                          'Acknowledge Request',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.periwinkle,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          elevation: 0,
                        ),
                      ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// CAREGIVER INVENTORY SCREEN 
// -------------------------------------------------------------
// -------------------------------------------------------------
// MEDICINE TAGS: scan the QR on a medicine to check its record or request a refill
// -------------------------------------------------------------
class MedicineTagScannerScreen extends StatefulWidget {
  const MedicineTagScannerScreen({super.key});

  @override
  State<MedicineTagScannerScreen> createState() => _MedicineTagScannerScreenState();
}

class _MedicineTagScannerScreenState extends State<MedicineTagScannerScreen> {
  bool _busy = false;
  String? _error;

  Future<void> _handle(String raw) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await SyncService.instance.scanMedicine(raw.trim());
    if (!mounted) return;
    if (result != null && result['status'] == 'success') {
      Navigator.pop(context, result);
    } else {
      setState(() {
        _busy = false;
        _error = (result?['message'] ?? 'Could not read that tag.').toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Scan Medicine Tag'),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      body: Stack(
        children: [
          MobileScanner(
            onDetect: (capture) {
              for (final barcode in capture.barcodes) {
                final value = barcode.rawValue;
                if (value != null && value.startsWith('ALALAY_MED:')) {
                  _handle(value);
                  break;
                }
              }
            },
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 40,
            child: Column(
              children: [
                if (_busy)
                  const CircularProgressIndicator(color: Colors.white)
                else if (_error != null)
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 24),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: AppColors.error, borderRadius: BorderRadius.circular(12)),
                    child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white)),
                  )
                else
                  const Text('Point the camera at the QR tag on the medicine', style: TextStyle(color: Colors.white70)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Future<int?> _askNumber(BuildContext context, String title, String label, String initial) {
  final c = TextEditingController(text: initial);
  return showDialog<int>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        keyboardType: TextInputType.number,
        autofocus: true,
        decoration: InputDecoration(labelText: label),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        ElevatedButton(
          onPressed: () => Navigator.pop(ctx, int.tryParse(c.text.trim())),
          style: ElevatedButton.styleFrom(backgroundColor: AppColors.periwinkle, foregroundColor: Colors.white),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

// What the caregiver sees after scanning: the record, a validation check, and what they can do next.
Future<void> showMedicineTagSheet(BuildContext context, Map<String, dynamic> result) {
  final item = Map<String, dynamic>.from(result['item'] as Map);
  final next = result['next_dose'] is Map ? Map<String, dynamic>.from(result['next_dose'] as Map) : null;
  final issues = ((result['issues'] as List?) ?? []).map((e) => e.toString()).toList();
  final pending = (result['pending_request'] as num?)?.toInt() ?? 0;
  final id = item['id'] as String;
  final name = item['medicine_name'] as String;
  final unit = item['unit_label'] as String;
  final qty = (item['quantity'] as num).toInt();
  final comp = (item['compartment'] as num?)?.toInt();
  final ok = issues.isEmpty;
  String nextText = 'No upcoming dose uses this medicine.';
  if (next != null) {
    final t = DateTime.parse(next['target_time'] as String).toLocal();
    final hour = t.hour % 12 == 0 ? 12 : t.hour % 12;
    nextText = 'Next dose: ${next['dosage']} at $hour:${t.minute.toString().padLeft(2, '0')} ${t.hour >= 12 ? 'PM' : 'AM'}';
  }
  final messenger = ScaffoldMessenger.of(context);

  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.of(ctx).viewInsets.bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.qr_code_2, color: AppColors.periwinkle),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(name, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: AppColors.navy)),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text('For ${item['patient_name']}', style: const TextStyle(color: AppColors.textSecondary)),
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: ok ? AppColors.successSoft : AppColors.warningSoft,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: ok ? AppColors.successBorder : AppColors.warningBorder),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(ok ? Icons.check_circle : Icons.warning_amber_rounded, color: ok ? AppColors.success : AppColors.warning, size: 20),
                      const SizedBox(width: 8),
                      Text(ok ? 'Record looks correct' : 'Please check', style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.navy)),
                    ],
                  ),
                  for (final i in issues)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text('• $i', style: const TextStyle(color: AppColors.textDeep, fontSize: 13)),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Text('$qty $unit left', style: const TextStyle(fontWeight: FontWeight.w700, color: AppColors.textDeep)),
            const SizedBox(height: 4),
            Text(comp == null ? 'Not loaded in the dispenser' : 'Loaded in compartment $comp', style: const TextStyle(color: AppColors.textSecondary)),
            const SizedBox(height: 4),
            Text(nextText, style: const TextStyle(color: AppColors.textSecondary)),
            if (pending > 0) ...[
              const SizedBox(height: 4),
              Text('A request for $pending more is already pending.', style: const TextStyle(color: AppColors.warning, fontWeight: FontWeight.w600)),
            ],
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              height: 46,
              child: ElevatedButton.icon(
                onPressed: () async {
                  await SyncService.instance.verifyMedicine(id);
                  if (ctx.mounted) Navigator.pop(ctx);
                  messenger.showSnackBar(const SnackBar(content: Text('Record marked as verified.'), backgroundColor: AppColors.success));
                },
                icon: const Icon(Icons.verified, color: Colors.white, size: 20),
                label: const Text('Mark record as verified', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(backgroundColor: AppColors.success, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)), elevation: 0),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      final n = await _askNumber(ctx, 'Request $name', 'How many $unit do you need?', '30');
                      if (n == null || n <= 0) return;
                      final sent = await SyncService.instance.requestMedicine(id, n);
                      if (ctx.mounted) Navigator.pop(ctx);
                      messenger.showSnackBar(SnackBar(
                        content: Text(sent ? 'Medicine request sent.' : 'Could not send the request.'),
                        backgroundColor: sent ? AppColors.success : AppColors.error,
                      ));
                    },
                    icon: const Icon(Icons.shopping_bag_outlined, size: 18),
                    label: const Text('Request medicine'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      final n = await _askNumber(ctx, 'Add stock: $name', 'Amount to add ($unit)', '10');
                      if (n == null || n <= 0) return;
                      await SyncService.instance.addStock(id, n);
                      if (ctx.mounted) Navigator.pop(ctx);
                      messenger.showSnackBar(const SnackBar(content: Text('Stock added.'), backgroundColor: AppColors.success));
                    },
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('Add stock'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

class CaregiverInventoryScreen extends StatefulWidget {
  const CaregiverInventoryScreen({super.key});

  @override
  State<CaregiverInventoryScreen> createState() => _CaregiverInventoryScreenState();
}

class _CaregiverInventoryScreenState extends State<CaregiverInventoryScreen> {
  void _showAddItemDialog() {
    final nameController = TextEditingController();
    final qtyController = TextEditingController(text: '30');
    final thresholdController = TextEditingController(text: '5');
    String unit = 'tabs';
    int? compartment;

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text('Add Medicine to Inventory'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: nameController,
                      decoration: const InputDecoration(labelText: 'Medicine name (e.g. Metformin 500mg)'),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: qtyController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(labelText: 'Starting quantity'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            initialValue: unit,
                            decoration: const InputDecoration(labelText: 'Unit'),
                            items: const [
                              DropdownMenuItem(value: 'tabs', child: Text('tabs')),
                              DropdownMenuItem(value: 'ml', child: Text('ml')),
                              DropdownMenuItem(value: 'units', child: Text('units')),
                              DropdownMenuItem(value: 'vials', child: Text('vials')),
                            ],
                            onChanged: (v) => setDialogState(() => unit = v ?? 'tabs'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: thresholdController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'Low stock warning at (quantity)'),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int?>(
                      initialValue: compartment,
                      decoration: const InputDecoration(labelText: 'Loaded in dispenser compartment'),
                      items: const [
                        DropdownMenuItem<int?>(value: null, child: Text('Not in the dispenser')),
                        DropdownMenuItem<int?>(value: 1, child: Text('Compartment 1')),
                        DropdownMenuItem<int?>(value: 2, child: Text('Compartment 2')),
                      ],
                      onChanged: (v) => setDialogState(() => compartment = v),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Stock goes down by one each time the dispenser releases a dose, including manual dispenses. Choose the compartment so those are counted.',
                      style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                ElevatedButton(
                  onPressed: () {
                    final name = nameController.text.trim();
                    if (name.isEmpty) return;
                    final qty = int.tryParse(qtyController.text.trim()) ?? 0;
                    final threshold = int.tryParse(thresholdController.text.trim()) ?? 5;
                    SyncService.instance.addInventoryItem(name, unit, qty, threshold, compartment: compartment);
                    Navigator.pop(context);
                  },
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.periwinkle, foregroundColor: Colors.white),
                  child: const Text('Add'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  // A printable QR for this medicine. Stick it on the box, then scan it with "Scan Medicine Tag".
  void _showTagQr(InventoryItemModel item) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Tag: ${item.medicineName}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(width: 200, height: 200, child: QrImageView(data: 'ALALAY_MED:${item.id}', backgroundColor: Colors.white)),
            const SizedBox(height: 8),
            const Text(
              'Print this and stick it on the medicine box.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
          ],
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
      ),
    );
  }

  void _showCompartmentDialog(InventoryItemModel item) {
    showDialog(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('Where is ${item.medicineName} loaded?'),
        children: [
          for (final c in <int?>[1, 2, null])
            SimpleDialogOption(
              onPressed: () {
                SyncService.instance.setInventoryCompartment(item.id, c);
                Navigator.pop(ctx);
              },
              child: Text(
                c == null ? 'Not in the dispenser' : 'Compartment $c',
                style: TextStyle(fontWeight: item.compartment == c ? FontWeight.bold : FontWeight.normal),
              ),
            ),
        ],
      ),
    );
  }

  void _showAddStockDialog(InventoryItemModel item) {
    final amountController = TextEditingController(text: '10');
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Add Stock: ${item.medicineName}'),
        content: TextField(
          controller: amountController,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: InputDecoration(labelText: 'Amount to add (${item.unitLabel})'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () {
              final amount = int.tryParse(amountController.text.trim()) ?? 0;
              if (amount > 0) {
                SyncService.instance.addStock(item.id, amount);
              }
              Navigator.pop(context);
            },
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.periwinkle, foregroundColor: Colors.white),
            child: const Text('Add'),
          ),
        ],
      ),
    );
  }



  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const OutOfPillsBanner(),
          const Text(
            'Inventory',
            style: TextStyle(
              color: AppColors.navy,
              fontSize: 26,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Stock automatically goes down each time a dose is\nmarked as given to the patient.',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 15,
              fontWeight: FontWeight.w400,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 24),

          SizedBox(
            width: double.infinity,
            height: 48,
            child: ElevatedButton.icon(
              onPressed: _showAddItemDialog,
              icon: const Icon(Icons.add, color: Colors.white, size: 20),
              label: const Text(
                'Add Medicine to Inventory',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Colors.white),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.periwinkle,
                elevation: 0,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: OutlinedButton.icon(
              onPressed: () async {
                final result = await Navigator.push<Map<String, dynamic>>(
                  context,
                  MaterialPageRoute(builder: (_) => const MedicineTagScannerScreen()),
                );
                if (result != null && context.mounted) showMedicineTagSheet(context, result);
              },
              icon: const Icon(Icons.qr_code_scanner, color: AppColors.periwinkle),
              label: const Text('Scan Medicine Tag', style: TextStyle(color: AppColors.periwinkle, fontWeight: FontWeight.bold, fontSize: 15)),
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: AppColors.periwinkle),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              ),
            ),
          ),
          const SizedBox(height: 28),

          ValueListenableBuilder<List<InventoryItemModel>>(
            valueListenable: globalInventoryItems,
            builder: (context, items, child) {
              if (items.isEmpty) {
                return Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.grey.shade100),
                  ),
                  child: const Column(
                    children: [
                      Icon(Icons.inventory_2_outlined, size: 40, color: AppColors.textSecondary),
                      SizedBox(height: 12),
                      Text(
                        'No medicines tracked yet.\nTap "Add Medicine to Inventory" to start.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: AppColors.textSecondary, fontSize: 14),
                      ),
                    ],
                  ),
                );
              }
              return Column(
                children: items.map((item) {
                  final isOut = item.quantity <= 0;
                  final isLow = !isOut && item.quantity <= item.lowStockThreshold;
                  final statusLabel = isOut ? 'Out of Stock' : (isLow ? 'Low Stock' : 'Healthy');
                  final statusIcon = isOut ? Icons.error : (isLow ? Icons.warning : Icons.check_circle);
                  final statusColor = isOut || isLow ? Colors.white : AppColors.success;
                  final statusBg = isOut ? AppColors.error : (isLow ? AppColors.warning : AppColors.successSoft);
                  final borderColor = isOut ? AppColors.errorBorder : (isLow ? AppColors.warningBorder : Colors.grey.shade100);

                  return Padding(
                    padding: const EdgeInsets.only(bottom: 16.0),
                    child: Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: borderColor, width: 1.5),
                        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.02), blurRadius: 8, offset: const Offset(0, 4))],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.medicineName,
                                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppColors.navy, height: 1.3),
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      '${item.quantity} ${item.unitLabel} remaining',
                                      style: const TextStyle(fontSize: 14, color: AppColors.textSecondary),
                                    ),
                                    const SizedBox(height: 8),
                                    InkWell(
                                      onTap: () => _showCompartmentDialog(item),
                                      borderRadius: BorderRadius.circular(20),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                        decoration: BoxDecoration(
                                          color: item.compartment == null ? AppColors.softGray : AppColors.softTeal,
                                          borderRadius: BorderRadius.circular(20),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              Icons.medication_liquid,
                                              size: 14,
                                              color: item.compartment == null ? AppColors.textSecondary : AppColors.turquoise,
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              item.compartment == null ? 'Not in the dispenser' : 'Compartment ${item.compartment}',
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                                color: item.compartment == null ? AppColors.textSecondary : AppColors.turquoise,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            const Icon(Icons.edit, size: 12, color: AppColors.textSecondary),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(color: statusBg, borderRadius: BorderRadius.circular(20)),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(statusIcon, size: 14, color: statusColor),
                                    const SizedBox(width: 4),
                                    Text(statusLabel, style: TextStyle(color: statusColor, fontSize: 12, fontWeight: FontWeight.bold)),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => _showAddStockDialog(item),
                                  icon: const Icon(Icons.add, size: 18, color: AppColors.periwinkle),
                                  label: const Text('Add Stock', style: TextStyle(color: AppColors.periwinkle, fontWeight: FontWeight.bold)),
                                  style: OutlinedButton.styleFrom(
                                    side: const BorderSide(color: AppColors.periwinkle),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                    padding: const EdgeInsets.symmetric(vertical: 10),
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Show medicine tag (QR)',
                                icon: const Icon(Icons.qr_code_2, color: AppColors.periwinkle),
                                onPressed: () => _showTagQr(item),
                              ),
                              const SizedBox(width: 4),
                              IconButton(
                                tooltip: 'Remove from inventory',
                                icon: const Icon(Icons.delete_outline, color: AppColors.error),
                                onPressed: () {
                                  showDialog(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                      title: const Text('Remove Item?'),
                                      content: Text('Remove ${item.medicineName} from inventory tracking?'),
                                      actions: [
                                        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                                        TextButton(
                                          onPressed: () {
                                            SyncService.instance.deleteInventoryItem(item.id);
                                            Navigator.pop(ctx);
                                          },
                                          child: const Text('Remove'),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                }).toList(),
              );
            },
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// CAREGIVER HISTORY SCREEN
// -------------------------------------------------------------
class CareGiverHistoryScreen extends StatelessWidget {
  const CareGiverHistoryScreen({super.key});

  String _formatTime(DateTime date) {
    int hour = date.hour;
    String minute = date.minute.toString().padLeft(2, '0');
    String ampm = hour >= 12 ? 'PM' : 'AM';
    hour = hour % 12 == 0 ? 12 : hour % 12;
    return '$hour:$minute $ampm';
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Request History',
            style: TextStyle(color: AppColors.navy, fontSize: 24, fontWeight: FontWeight.w800, letterSpacing: -0.5),
          ),
          const SizedBox(height: 4),
          const Text(
            'Recent activity and updates.',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 14, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 24),
          ValueListenableBuilder<List<HistoryLogModel>>(
            valueListenable: globalHistoryLogs,
            builder: (context, logs, child) {
              if (logs.isEmpty) {
                return const Center(child: Text('No recent activity.', style: TextStyle(color: AppColors.textSecondary)));
              }
              return Column(
                children: logs.map((log) => Padding(
                  padding: const EdgeInsets.only(bottom: 12.0),
                  child: _buildHistoryCard(
                    icon: log.icon,
                    title: log.title,
                    subtitle: log.subtitle == 'Sent to Caregiver' && log.patientName != null
                        ? 'Sent by ${log.patientName}'
                        : log.subtitle,
                    time: _formatTime(log.timestamp),
                    statusText: log.statusText,
                    audioPath: log.audioPath,
                  ),
                )).toList(),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryCard({
    required IconData icon, 
    required String title, 
    required String subtitle, 
    required String time, 
    required String statusText, 
    String? audioPath,
  }) {
    Color statusColor = statusText == 'Completed' || statusText == 'Acknowledged' 
        ? AppColors.success 
        : AppColors.periwinkle;
    Color statusBgColor = statusText == 'Completed' || statusText == 'Acknowledged' 
        ? AppColors.successSoft 
        : AppColors.softPeriwinkle;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.grey.shade200),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: const BoxDecoration(
              color: AppColors.softPeriwinkle,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: AppColors.periwinkle, size: 24),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: AppColors.navy)),
                const SizedBox(height: 4),
                Text('$subtitle • $time', style: const TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                if (audioPath != null) ...[
                  const SizedBox(height: 8),
                  GestureDetector(
                    onTap: () {
                      final player = AudioPlayer();
                      player.play(audioSourceFor(audioPath));
                    },
                    child: const Row(
                      children: [
                        Icon(Icons.play_circle_fill, color: AppColors.periwinkle, size: 20),
                        SizedBox(width: 4),
                        Text('Play Audio', style: TextStyle(color: AppColors.periwinkle, fontSize: 12, fontWeight: FontWeight.bold))
                      ],
                    ),
                  )
                ]
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: statusBgColor,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              statusText,
              style: TextStyle(color: statusColor, fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }
}