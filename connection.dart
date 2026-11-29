// חיבור לטלוויזיה אחת: צימוד (פורט 6467) ושליטה (פורט 6466)
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../remote.dart';
import '../store.dart';
import 'der.dart';
import 'identity.dart';
import 'proto.dart';

/// Android TV / Google TV (TCL ועוד) – פרוטוקול Android TV Remote v2
class TvConnection extends TvRemote {
  @override
  final TvDevice tv;
  final Identity identity;
  final VoidCallback onPairedChanged;
  TvConnection(this.tv, this.identity, this.onPairedChanged);

  @override
  TvStatus status = TvStatus.offline;
  @override
  String? error;
  @override
  bool? powered;
  @override
  bool? muted;
  int? volume;
  int? volumeMax;
  String? currentApp; // האפליקציה שפתוחה כרגע בטלוויזיה
  bool _appReported = false;
  @override
  bool imeActive = false; // הטלוויזיה דיווחה על שדה הקלדה
  @override
  bool get reportsIme => true;
  DateTime? imeAt; // מתי נפתח לאחרונה שדה הקלדה בטלוויזיה
  // מונים שהטלוויזיה שלחה בהודעת עריכה (כמו בספריות הקוד הפתוח), ומונים מהודעות פתיחת המקלדת.
  // לא ידוע בוודאות איזה זוג הטלוויזיה מצפה לקבל – שולחים עם שניהם
  int _imeCounter = 0;
  int _fieldCounter = 0;
  int _injCounter = 0;
  int _injField = 0;

  SecureSocket? _remote;
  SecureSocket? _pair;
  Timer? _retry;
  int _fails = 0;
  bool _disposed = false;
  bool _pairOk = false;
  String? _pairFail;
  // מספר ניסיון החיבור: ניסיון ישן שמסתיים באיחור לא דורס חיבור חדש
  int _gen = 0;
  // כמה פעמים ברצף הטלוויזיה דחתה את תעודת הטלפון (רק זה אומר שהצימוד באמת בוטל)
  int _rejects = 0;
  // בדיקת חיים: מתי הגיע מידע אחרון מהטלוויזיה, והמרווח בין ה־ping שלה
  DateTime _lastRx = DateTime.now();
  DateTime? _lastPing;
  Duration? _pingGap;
  Timer? _watch;

  void _set(TvStatus s, {String? err}) {
    if (_disposed) return;
    status = s;
    error = err;
    notifyListeners();
  }

  SecurityContext _ctx() => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(identity.certPem))
    ..usePrivateKeyBytes(utf8.encode(identity.keyPem));

  // ---------- שליטה ----------

  bool _connectingNow = false;
  bool _waking = false;
  DateTime? _homeAfterWake;

  @override
  Future<void> connect() async {
    _retry?.cancel();
    _closeSockets();
    if (_disposed) return;
    if (!tv.paired) return startPairing();
    final gen = _gen;
    _set(TvStatus.connecting);
    try {
      _connectingNow = true;
      final s = await SecureSocket.connect(tv.host, 6466,
              context: _ctx(),
              onBadCertificate: (_) => true,
              timeout: const Duration(seconds: 5))
          .whenComplete(() => _connectingNow = false);
      if (_disposed || gen != _gen) {
        s.destroy();
        return;
      }
      _remote = s;
      _lastRx = DateTime.now();
      _lastPing = null;
      _pingGap = null;
      final reader = FrameReader(_onRemote);
      s.listen((Uint8List d) {
        _lastRx = DateTime.now();
        reader.add(d);
      },
          onDone: () => _onRemoteClosed(s, null),
          onError: (e) => _onRemoteClosed(s, e),
          cancelOnError: true);
    } on TlsException catch (e) {
      if (gen != _gen) return;
      _onTlsFailure(e);
    } catch (e) {
      if (gen != _gen) return;
      _scheduleRetry('הטלוויזיה לא עונה – בדוק שהיא דלוקה ושהכתובת נכונה');
    }
  }

  /// האם השגיאה היא דחייה מפורשת של תעודת הטלפון (הטלוויזיה שכחה את הצימוד),
  /// ולא תקלת רשת רגעית (ניתוק, איפוס, פסק זמן, טלוויזיה שמתעוררת)
  static bool _looksRejected(Object? e) {
    final s = '$e'.toUpperCase();
    return s.contains('CERTIFICATE') || s.contains('UNKNOWN_CA') || s.contains('ACCESS_DENIED');
  }

  /// שגיאת הצפנה בערוץ השליטה. מבטלים צימוד רק אם הטלוויזיה דחתה את התעודה פעמיים ברצף;
  /// כל תקלה אחרת – מנסים שוב, והצימוד נשמר
  void _onTlsFailure(Object e) {
    if (!_waking && _looksRejected(e)) {
      _rejects++;
      if (_rejects >= 2) {
        _rejects = 0;
        _unpaired();
        return;
      }
    } else {
      _rejects = 0;
    }
    _scheduleRetry(_waking
        ? 'הטלוויזיה מתעוררת…'
        : _fails >= 3
            ? 'החיבור נקטע שוב ושוב. אם הטלוויזיה שכחה את הטלפון – בחר "צמד / אשר מחדש"'
            : 'החיבור נקטע – מנסה שוב');
  }

  /// החיבור "מת בשקט"? הטלוויזיה שולחת ping כל כמה שניות; אם לא הגיע ממנה כלום הרבה זמן –
  /// החיבור כבר לא עובד, גם אם מערכת ההפעלה עוד לא דיווחה על כך
  bool get _stale {
    final gap = _pingGap;
    if (_remote == null || gap == null) return false;
    final limit = Duration(milliseconds: max(16000, gap.inMilliseconds * 3));
    return DateTime.now().difference(_lastRx) > limit;
  }

  /// סוגר חיבור מת. המסך הראשי מתחבר מחדש לבד, ולחיצות שמגיעות בינתיים נשמרות בתור
  void _dropStale() {
    final s = _remote;
    _remote = null;
    _watch?.cancel();
    s?.destroy();
    _set(TvStatus.offline);
  }

  void _onRemote(Uint8List m) {
    final f = PbFields.decode(m);
    if (f.has(1)) {
      // RemoteConfigure – מציגים את עצמנו
      _raw(Pb().msg(
          1,
          Pb().int32(1, 622).msg(
              2,
              Pb()
                  .str(1, 'Phone ${identity.deviceId}')
                  .str(2, 'TCL Remote')
                  .int32(3, 1)
                  .str(4, '1')
                  .str(5, 'il.lior.tclremote')
                  .str(6, '1.0.0'))));
      _fails = 0;
      _rejects = 0;
      _readyAt = DateTime.now();
      _watch?.cancel();
      _watch = Timer.periodic(const Duration(seconds: 5), (_) {
        if (isReady && _stale) _dropStale();
      });
      _set(TvStatus.ready);
      _flushPending();
      final w = _homeAfterWake;
      if (w != null && DateTime.now().difference(w).inSeconds < 60) {
        _homeAfterWake = null;
        Timer(const Duration(seconds: 3), () => sendKey(3)); // מסך הבית במקום יוטיוב
      }
      if (tv.mac == null) _findMac();
    } else if (f.has(2)) {
      _raw(Pb().msg(2, Pb().int32(1, 622)));
    } else if (f.has(8)) {
      final ping = f.msg(8);
      final now = DateTime.now();
      final lp = _lastPing;
      if (lp != null) _pingGap = now.difference(lp);
      _lastPing = now;
      _raw(Pb().msg(9, Pb().int32(1, ping?.int32(1) ?? 0)));
    } else if (f.has(20)) {
      final inject = f.msg(20);
      final app = inject?.msg(1);
      final field = inject?.msg(2);
      if (app != null) _injCounter = app.int32(1, _injCounter);
      if (field != null) {
        _injField = field.int32(1, _injField);
        imeActive = true;
        imeAt = DateTime.now();
      }
      final pkg = app?.str(12);
      if (pkg != null && pkg.isNotEmpty) {
        currentApp = pkg;
        _appReported = true;
      }
      notifyListeners();
    } else if (f.has(21)) {
      final b = f.msg(21)!;
      _imeCounter = b.int32(1, _imeCounter);
      _fieldCounter = b.int32(2, _fieldCounter);
      imeActive = true;
      imeAt = DateTime.now();
      notifyListeners();
    } else if (f.has(22)) {
      final field = f.msg(22)?.msg(2);
      if (field != null) _injField = field.int32(1, _injField);
      imeActive = true;
      imeAt = DateTime.now();
      notifyListeners();
    } else if (f.has(40)) {
      final on = f.msg(40)?.int32(1) == 1;
      // ב"התחלה מהירה" ה־TCL מדווחת "דלוקה" גם כשהמסך כבוי – לכן דיווח "דלוקה" לא גובר
      // על כיבוי שהשלט עשה. דיווח "כבויה" כן אמין
      if (on && _lastPower == 'off') {
        powered = false;
      } else {
        powered = on;
        final r = _readyAt;
        if (!on && r != null && DateTime.now().difference(r).inSeconds > 3) _lastPower = 'off';
      }
      notifyListeners();
    } else if (f.has(50)) {
      final v = f.msg(50)!;
      volumeMax = v.int32(6);
      volume = v.int32(7);
      muted = v.int32(8) == 1;
      notifyListeners();
    }
  }

  void _onRemoteClosed(SecureSocket s, Object? e) {
    if (_remote != s) return;
    _remote = null;
    _watch?.cancel();
    if (_disposed) return;
    final wasReady = status == TvStatus.ready;
    // שגיאת הצפנה לפני שהחיבור מוכן: אולי דחיית תעודה ואולי תקלה רגעית – מחליטים ב־_onTlsFailure
    if (!wasReady && e != null && (e is TlsException || _looksRejected(e))) {
      _onTlsFailure(e);
      return;
    }
    if (wasReady) {
      // החיבור נסגר (למשל טלפון אחר התחבר) – מתחברים שוב רק כשמשתמשים בשלט
      _set(TvStatus.offline);
      return;
    }
    _scheduleRetry('החיבור נסגר');
  }

  void _unpaired() {
    tv.paired = false;
    onPairedChanged();
    startPairing();
  }

  void _scheduleRetry(String? err) {
    if (_disposed) return;
    _fails++;
    _set(_fails > 2 ? TvStatus.error : TvStatus.connecting, err: err);
    final secs = min(20, max(2, _fails * 3));
    _retry?.cancel();
    _retry = Timer(Duration(seconds: secs), connect);
  }

  /// הודעות פרוטוקול (תשובות לטלוויזיה) – נשלחות מיד, גם לפני שהחיבור מוכן
  void _raw(Pb msg) {
    try {
      _remote?.add(msg.framed());
    } catch (_) {}
  }

  final _pending = <({Uint8List data, DateTime at})>[];

  void _send(Pb msg) {
    final data = msg.framed();
    if (isReady && _remote != null && !_stale) {
      try {
        _remote!.add(data);
        return;
      } catch (_) {}
    }
    // החיבור נראה מחובר אבל מת בשקט – לא שולחים "לאוויר": שומרים את הפקודה ומתחברים מחדש
    if (isReady) _dropStale();
    // לא מחובר כרגע: שומרים את הפקודה ומתחברים מחדש
    if (_pending.length < 12) _pending.add((data: data, at: DateTime.now()));
    if (status == TvStatus.offline || status == TvStatus.error) {
      _fails = 0;
      connect();
    }
  }

  void _flushPending() {
    final now = DateTime.now();
    final items = List.of(_pending);
    _pending.clear();
    for (final p in items) {
      if (now.difference(p.at).inSeconds > 6) continue;
      try {
        _remote?.add(p.data);
      } catch (_) {}
    }
  }

  /// אפשר לשלוח פקודות: מחובר, או שאפשר להתחבר מחדש אוטומטית
  @override
  bool get canSend => tv.paired && status != TvStatus.pairing;

  @override
  /// טלוויזיות עם Chromecast מובנה מוסרות את כתובת ה־MAC בפורט 8008
  Future<void> _findMac() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client.getUrl(
          Uri.parse('http://${tv.host}:8008/setup/eureka_info?params=device_info,net'));
      final res = await req.close().timeout(const Duration(seconds: 3));
      final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 3));
      final found = RegExp(r'"(?:mac_address|macAddress|ethernet_mac_address|wifi_mac)"\s*:\s*"([^"]+)"')
          .allMatches(body)
          .map((m) => m.group(1));
      final merged = mergeMacs(tv.mac, found);
      if (merged != null) {
        tv.mac = merged;
        onPairedChanged();
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  void repair() {
    tv.paired = false;
    onPairedChanged();
    startPairing();
  }

  @override
  void sendText(String text) => sendImeText(text);

  @override
  void sendKey(int code, {int direction = 3}) =>
      _send(Pb().msg(10, Pb().int32(1, code).int32(2, direction)));

  /// כותב טקסט ישירות לשדה שפתוח בטלוויזיה (מחליף את התוכן שבו). תומך בעברית
  void sendImeText(String text) {
    if (text.isEmpty) return;
    final pos = text.length - 1;
    final pairs = <(int, int)>{
      (_imeCounter, _fieldCounter),
      (_injCounter, _injField),
      (_imeCounter, _injField),
      (_injCounter, _fieldCounter),
    };
    for (final (ime, field) in pairs) {
      _send(Pb().msg(
          21,
          Pb().int32(1, ime).int32(2, field).msg(
              3,
              Pb().int32(1, 1).msg(
                  2, Pb().int32(1, pos).int32(2, pos).str(3, text)))));
    }
  }


  /// מדליק: WAKEUP, ואם הטלוויזיה לא דיווחה שנדלקה – "בית" (חלק מטלוויזיות TCL מתעלמות מ־WAKEUP)
  Future<String> _turnOn() async {
    sendKey(224);
    await Future.delayed(const Duration(milliseconds: 250));
    sendKey(3); // "בית" – מה שבאמת מעיר את ה־TCL
    _lastPower = 'on';
    powered = true;
    notifyListeners();
    return 'on';
  }

  /// מה השלט עשה בפעם האחרונה. גובר על הדיווח של הטלוויזיה, שלא תמיד נכון בהמתנה
  String? _lastPower;
  DateTime? _readyAt;

  /// מחכה רגע לדיווח מהטלוויזיה אם היא דלוקה או בהמתנה
  Future<void> _waitPowerState() async {
    for (var i = 0; i < 8 && powered == null; i++) {
      await Future.delayed(const Duration(milliseconds: 125));
    }
  }

  /// הדלקה/כיבוי
  /// 'off' – נשלח כיבוי, 'on' – נשלחה הדלקה, 'waking' – נשלח Wake-on-LAN, 'unreachable' – אין קשר
  @override
  Future<String> power() async {
    if (isReady) {
      final bool on;
      if (_lastPower != null) {
        on = _lastPower == 'on';
      } else {
        await _waitPowerState();
        on = powered != false;
      }
      if (!on) return _turnOn();
      sendKey(26);
      _lastPower = 'off';
      powered = false;
      notifyListeners();
      return 'off';
    }

    // לא מחובר: מעירים בכמה דרכים במקביל ומנסים להתחבר שוב ושוב
    var wol = false;
    final mac = tv.mac;
    if (mac != null) wol = await wakeOnLan(mac, tv.host);
    _fails = 0;
    _waking = true;
    Timer(const Duration(seconds: 40), () => _waking = false);
    connect();
    var dialed = false;
    for (var t = 0; t < 100; t++) {
      await Future.delayed(const Duration(milliseconds: 250));
      if (_disposed) return 'unreachable';
      if (isReady) {
        await Future.delayed(const Duration(milliseconds: 300));
        // לחצו הדלקה כשהשלט לא היה מחובר – כמעט תמיד כי הטלוויזיה כבויה
        return _turnOn();
      }
      if (dialed) {
        // הטלוויזיה התעוררה דרך "שידור" ליוטיוב. כשהחיבור יחזור – חוזרים למסך הבית
        _homeAfterWake = DateTime.now();
        for (final s in [2, 5, 9, 14, 20, 30]) {
          Timer(Duration(seconds: s), () {
            if (!_disposed && !isReady && status != TvStatus.pairing && !_connectingNow) connect();
          });
        }
        return 'on';
      }
      // כל 3 שניות: עוד פקודת הדלקה ועוד ניסיון חיבור
      if (t > 0 && t % 12 == 0) {
        if (mac != null) wakeOnLan(mac, tv.host);
        if (!isReady && status != TvStatus.pairing && !_connectingNow) connect();
      }
      // אחרי 3 שניות בלי תשובה: "שידור" ליוטיוב – מעיר הרבה טלוויזיות Google TV
      if (t == 12 && !dialed) {
        dialLaunch(tv.host, 'YouTube').then((ok) {
          if (ok) dialed = true;
        });
      }
    }
    if (dialed) return 'waking';
    if (wol) {
      for (final s in [5, 10, 20, 30]) {
        Timer(Duration(seconds: s), () {
          if (!_disposed && !isReady && status != TvStatus.pairing) connect();
        });
      }
      return 'waking';
    }
    return 'unreachable';
  }

  void sendAppLink(String link) => _send(Pb().msg(90, Pb().str(1, link)));

  static const _knownLinks = {
    'com.google.android.youtube.tv': ['https://www.youtube.com'],
    'com.netflix.ninja': ['https://www.netflix.com/title'],
    'com.amazon.amazonvideo.livingroom': ['https://app.primevideo.com'],
    'com.disney.disneyplus': ['https://www.disneyplus.com'],
  };

  /// פותח אפליקציה. 'link' – נפתחה ישירות, 'store' – נפתח דף האפליקציה בחנות
  @override
  String launchApp(String pkg) {
    if (pkg.contains('://') || pkg.startsWith('intent:')) {
      sendAppLink(pkg);
      return 'link';
    }
    final known = _knownLinks[pkg];
    if (known != null) {
      sendAppLink(known.first);
      return 'link';
    }
    // לאפליקציות בלי קישור ישיר: דף האפליקציה ב-Google Play, ואז לחיצה על "פתיחה"
    sendAppLink('https://play.google.com/store/apps/details?id=$pkg');
    Timer(const Duration(milliseconds: 4000), () {
      if (isReady) sendKey(23); // OK על הכפתור "פתיחה"
    });
    return 'store';
  }

  // ---------- חיפוש (לפקודות קוליות) ----------

  Future<bool> _waitFor(bool Function() test, int ms) async {
    for (var t = 0; t < ms ~/ 200; t++) {
      if (test()) return true;
      await Future.delayed(const Duration(milliseconds: 200));
      if (_disposed) return false;
    }
    return test();
  }

  /// מחכה שהחיבור יהיה מוכן (ומתחבר מחדש אם צריך)
  @override
  Future<bool> waitReady({int ms = 7000}) async {
    if (isReady) return true;
    if (!canSend) return false;
    if (status == TvStatus.offline || status == TvStatus.error) {
      _fails = 0;
      connect();
    }
    return _waitFor(() => isReady, ms);
  }

  static const youtubePkg = 'com.google.android.youtube.tv';

  /// מחפש טקסט בתוך אפליקציה.
  /// 'link' – נשלח קישור חיפוש ישיר, 'typed' – החיפוש הוקלד בשדה החיפוש,
  /// 'no_field' – שדה החיפוש לא נפתח, 'offline' – אין חיבור
  @override
  Future<String> searchIn(AppButton app, String query, {bool preferLink = true}) async {
    final pkg = app.package;
    if (!await waitReady()) return 'offline';

    if (pkg == youtubePkg) {
      // מנגנים ישר את התוצאה הראשונה (מוצאים אותה מהטלפון)
      if (preferLink) {
        final v = await findYoutubeVideo(query);
        if (v != null) {
          sendAppLink('https://www.youtube.com/watch?v=$v');
          return 'video';
        }
      }
      sendAppLink('https://www.youtube.com/results?search_query=${Uri.encodeQueryComponent(query)}');
      return 'link';
    }

    // פותחים את האפליקציה (אם היא לא פתוחה כבר) ומחכים שתיטען
    if (currentApp != pkg) {
      launchApp(pkg);
      if (_appReported) {
        await _waitFor(() => currentApp == pkg, 15000);
      } else {
        await Future.delayed(const Duration(seconds: 6));
      }
      await Future.delayed(const Duration(milliseconds: 2500));
    }
    if (!isReady) return 'offline';

    // מקש החיפוש פותח את מסך החיפוש של האפליקציה
    var before = imeAt;
    sendKey(84);
    var field = await _waitFor(() => imeAt != null && imeAt != before, 4000);
    if (!field) {
      // ניסיון נוסף: חלק מהאפליקציות צריכות לחיצת OK על תיבת החיפוש
      before = imeAt;
      sendKey(23);
      field = await _waitFor(() => imeAt != null && imeAt != before, 3000);
    }
    if (!field) return 'no_field';

    await Future.delayed(const Duration(milliseconds: 400));
    sendImeText(query);
    await Future.delayed(const Duration(milliseconds: 1000));
    sendKey(66); // Enter – מריץ את החיפוש
    return 'typed';
  }

  // ---------- צימוד ----------

  Pb _pairMsg() => Pb().int32(1, 2).int32(2, 200);
  Pb _encoding() => Pb().int32(1, 3).int32(2, 6); // הקסה, 6 תווים

  Future<void> startPairing() async {
    _retry?.cancel();
    _closeSockets();
    final gen = _gen;
    _pairOk = false;
    _pairFail = null;
    _set(TvStatus.connecting);
    try {
      final s = await SecureSocket.connect(tv.host, 6467,
          context: _ctx(),
          onBadCertificate: (_) => true,
          timeout: const Duration(seconds: 5));
      if (_disposed || gen != _gen) {
        s.destroy();
        return;
      }
      _pair = s;
      final reader = FrameReader(_onPair);
      s.listen(reader.add,
          onDone: () => _onPairClosed(s),
          onError: (_) => _onPairClosed(s),
          cancelOnError: true);
      s.add(_pairMsg()
          .msg(10, Pb().str(1, 'atvremote').str(2, 'TCL Remote ${identity.deviceId}'))
          .framed());
    } catch (e) {
      if (gen != _gen) return;
      _set(TvStatus.error,
          err: 'לא ניתן להתחבר לטלוויזיה – בדוק שהיא דלוקה ושהכתובת נכונה');
    }
  }

  void _onPair(Uint8List m) {
    final f = PbFields.decode(m);
    final st = f.int32(2);
    if (st != 200) {
      _pairFail = st == 402 ? 'קוד שגוי' : 'הטלוויזיה דחתה את הצימוד ($st)';
      final s = _pair;
      s?.destroy();
      _onPairClosed(s);
      return;
    }
    if (f.has(11)) {
      _pair?.add(_pairMsg()
          .msg(20, Pb().msg(1, _encoding()).int32(3, 1))
          .framed());
    } else if (f.has(20)) {
      _pair?.add(_pairMsg()
          .msg(30, Pb().msg(1, _encoding()).int32(2, 1))
          .framed());
    } else if (f.has(31)) {
      _set(TvStatus.pairing); // הקוד מופיע עכשיו על המסך
    } else if (f.has(41)) {
      _pairOk = true;
      final s = _pair;
      s?.destroy();
      _onPairClosed(s);
    }
  }

  void _onPairClosed(SecureSocket? s) {
    if (s == null || _pair != s) return;
    _pair = null;
    if (_disposed) return;
    if (_pairOk) {
      _pairOk = false;
      tv.paired = true;
      onPairedChanged();
      Timer(const Duration(seconds: 1), connect);
    } else if (status != TvStatus.ready) {
      _set(TvStatus.error, err: _pairFail ?? 'הצימוד הופסק – נסה שוב');
    }
  }

  /// מחזיר false אם הקוד שגוי (אפשר לנסות שוב)
  @override
  bool get usesCode => true;

  @override
  bool submitCode(String input) {
    final code = input.trim().toUpperCase();
    if (!RegExp(r'^[0-9A-F]{6}$').hasMatch(code)) return false;
    final cert = _pair?.peerCertificate;
    if (cert == null) return false;
    final server = rsaPublicFromCert(cert.der);
    final hash = sha256.convert([
      ...Der.unsignedBytes(identity.n),
      ...Der.unsignedBytes(identity.e),
      ...Der.unsignedBytes(server.n),
      ...Der.unsignedBytes(server.e),
      int.parse(code.substring(2, 4), radix: 16),
      int.parse(code.substring(4, 6), radix: 16),
    ]).bytes;
    if (hash[0] != int.parse(code.substring(0, 2), radix: 16)) return false;
    _pair?.add(_pairMsg().msg(40, Pb().bytes(1, hash)).framed());
    _set(TvStatus.connecting);
    return true;
  }

  // ---------- כללי ----------

  void _closeSockets() {
    _gen++; // ניסיון חיבור שעוד באמצע כבר לא רלוונטי
    _watch?.cancel();
    final r = _remote, p = _pair;
    _remote = null;
    _pair = null;
    r?.destroy();
    p?.destroy();
  }

  @override
  void disconnect() {
    _retry?.cancel();
    _closeSockets();
    _set(TvStatus.offline);
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _closeSockets();
    super.dispose();
  }
}

/// שליחת "חבילת קסם" להדלקת הטלוויזיה (Wake-on-LAN)
Future<bool> wakeOnLan(String mac, String host) async {
  final macs = macList(mac);
  if (macs.isEmpty) return false;
  final packets = [
    for (final one in macs)
      () {
        final m = one.split(':').map((h) => int.parse(h, radix: 16)).toList();
        return <int>[...List.filled(6, 0xff), for (var i = 0; i < 16; i++) ...m];
      }()
  ];
  final p = host.split('.');
  final targets = <String>[
    '255.255.255.255',
    if (p.length == 4) '${p[0]}.${p[1]}.${p[2]}.255',
    if (p.length == 4) '${p[0]}.${p[1]}.255.255',
    host,
  ];
  var sent = false;
  RawDatagramSocket? sock;
  try {
    sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    sock.broadcastEnabled = true;
    // כרטיס רשת "ישן" לפעמים מפספס את החבילות הראשונות – שולחים במשך כ־3 שניות
    for (var round = 0; round < 10; round++) {
      for (final packet in packets) {
        for (final t in targets) {
          for (final port in [9, 7]) {
            try {
              if (sock.send(packet, InternetAddress(t), port) > 0) sent = true;
            } catch (_) {}
          }
        }
      }
      await Future.delayed(const Duration(milliseconds: 300));
    }
  } catch (_) {
  } finally {
    sock?.close();
  }
  return sent;
}
