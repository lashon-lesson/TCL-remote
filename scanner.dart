// חיפוש טלוויזיות ברשת: Android TV (פורט 6466), סמסונג (8001), LG (3000/3001) ו-VIDAA (36669)
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'samsung.dart';
import 'store.dart';
import 'vidaa.dart';

typedef FoundTv = ({String ip, String brand, String name});

Future<bool> _open(String ip, int port, {int ms = 700}) async {
  try {
    final s = await Socket.connect(ip, port, timeout: Duration(milliseconds: ms));
    s.destroy();
    return true;
  } catch (_) {
    return false;
  }
}

/// מזהה איזה סוג טלוויזיה נמצא בכתובת, או null אם לא נמצאה
Future<FoundTv?> detectTv(String ip, {int ms = 1000}) async {
  final r = await Future.wait([
    _open(ip, 6466, ms: ms),
    _open(ip, 8001, ms: ms),
    _open(ip, 3000, ms: ms),
    _open(ip, 3001, ms: ms),
    _open(ip, vidaaPort, ms: ms),
    _open(ip, 8002, ms: ms),
  ]);
  if (r[1]) {
    final info = await samsungInfo(ip) ?? await samsungInfo(ip); // ניסיון שני: טלוויזיה בהמתנה עונה לאט
    if (info != null) return (ip: ip, brand: 'samsung', name: info.name);
    // שני הפורטים של שלט סמסונג פתוחים – כמעט בוודאות סמסונג, גם אם דף הפרטים לא ענה
    if (r[5] && !r[0]) return (ip: ip, brand: 'samsung', name: '');
  }
  if (r[0]) return (ip: ip, brand: 'atv', name: '');
  if (r[4]) {
    final info = await vidaaInfo(ip);
    return (ip: ip, brand: 'vidaa', name: info?.name ?? '');
  }
  if (r[2] || r[3]) return (ip: ip, brand: 'lg', name: 'LG TV');
  return null;
}

bool _isPrivate(String ip) =>
    ip.startsWith('192.168.') ||
    ip.startsWith('10.') ||
    RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip);

/// מכשירים שעונים לחיפוש SSDP (רוב הטלוויזיות החכמות מכריזות על עצמן כך).
/// התשובות מגיעות ישירות לטלפון, כך שזה עובד גם בלי הרשאת multicast
Future<Set<String>> _ssdpHosts({int ms = 3000}) async {
  final hosts = <String>{};
  RawDatagramSocket? sock;
  try {
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    sock = s;
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      final d = s.receive();
      if (d != null) hosts.add(d.address.address);
    });
    const targets = [
      'ssdp:all',
      'urn:dial-multiscreen-org:service:dial:1',
      'urn:samsung.com:device:RemoteControlReceiver:1',
      'urn:lge-com:service:webos-second-screen:1',
      'urn:schemas-upnp-org:device:MediaRenderer:1',
    ];
    for (var round = 0; round < 2; round++) {
      for (final st in targets) {
        final msg = utf8.encode('M-SEARCH * HTTP/1.1\r\n'
            'HOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 2\r\n'
            'ST: $st\r\n\r\n');
        try {
          s.send(msg, InternetAddress('239.255.255.250'), 1900);
        } catch (_) {}
      }
      await Future.delayed(Duration(milliseconds: ms ~/ 2));
    }
  } catch (_) {
  } finally {
    sock?.close();
  }
  return hosts;
}

/// [extraPrefixes] – רשתות נוספות לסריקה (למשל הרשת שבה הטלוויזיה הייתה קודם)
Future<List<FoundTv>> scanForTvs(
    {void Function(double)? onProgress, Set<String> extraPrefixes = const {}}) async {
  // חיפוש SSDP רץ במקביל לסריקת הכתובות – מוצא גם טלוויזיה שעונה לאט או ברשת אחרת
  final ssdp = _ssdpHosts();
  final ifaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4, includeLoopback: false);

  bool isWifi(String name) =>
      name.startsWith('wlan') || name.startsWith('en') || name.startsWith('eth');

  final prefixes = <String>{};
  for (final wifiOnly in [true, false]) {
    for (final i in ifaces) {
      if (wifiOnly && !isWifi(i.name)) continue;
      for (final a in i.addresses) {
        if (!_isPrivate(a.address)) continue;
        final p = a.address.split('.');
        prefixes.add('${p[0]}.${p[1]}.${p[2]}');
      }
    }
    if (prefixes.isNotEmpty) break;
  }
  prefixes.addAll(extraPrefixes);

  final hosts = [
    for (final p in prefixes)
      for (var n = 1; n < 255; n++) '$p.$n'
  ];
  final found = <FoundTv>[];
  var done = 0;
  const batch = 48;
  for (var i = 0; i < hosts.length; i += batch) {
    final chunk = hosts.sublist(i, min(i + batch, hosts.length));
    await Future.wait(chunk.map((ip) async {
      final t = await detectTv(ip);
      if (t != null) found.add(t);
    }));
    done += chunk.length;
    onProgress?.call(hosts.isEmpty ? 1 : done / hosts.length);
  }
  // מכשירים שענו ל־SSDP ועוד לא זוהו: בודקים שוב, עם יותר זמן
  final more = [
    for (final ip in await ssdp)
      if (_isPrivate(ip) && !found.any((f) => f.ip == ip)) ip
  ];
  await Future.wait(more.map((ip) async {
    final t = await detectTv(ip, ms: 2000);
    if (t != null && !found.any((f) => f.ip == ip)) found.add(t);
  }));
  found.sort((a, b) =>
      int.parse(a.ip.split('.').last).compareTo(int.parse(b.ip.split('.').last)));
  return found;
}


/// כתובות MAC שטלוויזיה עם Chromecast מובנה מוסרת (פורט 8008)
Future<List<String>> castMacs(String ip) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final req =
        await client.getUrl(Uri.parse('http://$ip:8008/setup/eureka_info?params=device_info,net'));
    final res = await req.close().timeout(const Duration(seconds: 3));
    final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 3));
    return macList(RegExp(r'"(?:mac_address|macAddress|ethernet_mac_address|wifi_mac)"\s*:\s*"([^"]+)"')
        .allMatches(body)
        .map((m) => m.group(1))
        .join(','));
  } catch (_) {
    return const [];
  } finally {
    client.close(force: true);
  }
}

Future<List<String>> _macsOf(FoundTv t) async => switch (t.brand) {
      'samsung' => macList((await samsungInfo(t.ip))?.mac),
      'vidaa' => macList((await vidaaInfo(t.ip))?.mac),
      'atv' => await castMacs(t.ip),
      _ => const <String>[],
    };

/// הטלוויזיה קיבלה מהראוטר כתובת חדשה? מחפש אותה ברשת.
/// מחזיר את הכתובת החדשה, או null אם לא נמצאה בוודאות
Future<String?> relocateTv(TvDevice tv, Set<String> takenHosts) async {
  // אם בכתובת הישנה עדיין יש טלוויזיה מאותו סוג – לא מחפשים
  final here = await detectTv(tv.host, ms: 1500);
  if (here != null && here.brand == tv.brand) return null;

  // סורקים גם את הרשת שבה הטלוויזיה הייתה (אם היא לא הרשת של הטלפון)
  final p = tv.host.split('.');
  final old = p.length == 4 && _isPrivate(tv.host) ? {'${p[0]}.${p[1]}.${p[2]}'} : <String>{};
  final found = await scanForTvs(extraPrefixes: old);
  return pickMovedTv(tv, found, takenHosts);
}

/// מבין הטלוויזיות שנמצאו – איזו היא [tv] שעברה לכתובת אחרת. null אם לא ברור.
/// [requireMac] – רק התאמה לפי כתובת MAC (למשל כשמוסיפים טלוויזיה חדשה מאותו סוג)
Future<String?> pickMovedTv(TvDevice tv, List<FoundTv> found, Set<String> takenHosts,
    {bool requireMac = false}) async {
  final cands = [
    for (final t in found)
      if (t.brand == tv.brand && t.ip != tv.host && !takenHosts.contains(t.ip)) t
  ];
  if (cands.isEmpty) return null;

  final mine = macList(tv.mac);
  if (mine.isNotEmpty) {
    final unknown = <FoundTv>[];
    for (final t in cands) {
      final m = await _macsOf(t);
      if (m.any(mine.contains)) return t.ip;
      if (m.isEmpty) unknown.add(t);
    }
    if (requireMac) return null;
    // יש לנו MAC אבל אף טלוויזיה לא התאימה – אולי היא לא מוסרת MAC
    return _single(tv, unknown);
  }
  if (requireMac) return null;
  return _single(tv, cands);
}

/// מועמדת יחידה – או, אם יש כמה, היחידה שהשם שלה זהה לשם הטלוויזיה השמורה
String? _single(TvDevice tv, List<FoundTv> cands) {
  if (cands.length == 1) return cands.first.ip;
  final named = [for (final t in cands) if (t.name.isNotEmpty && t.name == tv.name) t];
  return named.length == 1 ? named.first.ip : null;
}
